package main

import "base:runtime"
import "core:sync"
import "core:thread"
import "cosmos:host"

// Which queued request a Worker takes next.
Worker_Order :: enum {
	// The oldest, for jobs that must run in the order they were asked for.
	Fifo,
	// The newest, so what is wanted now goes before what was wanted a moment ago.
	Lifo,
}

/*
A background thread that runs queued requests one at a time with `run`, which posts its results to the
inbox with worker_post; the inbox's waker wakes the UI, which takes them with worker_take. The thread has
its own temp allocator, freed after every request, so it never shares the UI thread's. `cancel`, which
`run` hands to what it runs, is set by worker_cancel and worker_destroy and cleared by worker_submit.
*/
Worker :: struct($Req, $Res: typeid) {
	thread:       ^thread.Thread,
	mutex:        sync.Mutex,
	cond:         sync.Cond,
	queue:        [dynamic]Req,
	order:        Worker_Order,
	stop:         bool,
	cancel:       bool,
	inbox:        host.Inbox(Res),
	run:          proc(w: ^Worker(Req, Res), request: ^Req),
	free_request: proc(request: ^Req),
	free_result:  proc(result: ^Res),
}

/*
Starts a worker that runs each request with `run` and then frees it with `free_request`; results it could
not hand over are freed with `free_result`. Nil when the thread could not start.
*/
worker_create :: proc(
	$Req, $Res: typeid,
	run: proc(w: ^Worker(Req, Res), request: ^Req),
	free_request: proc(request: ^Req),
	free_result: proc(result: ^Res),
	order: Worker_Order,
	waker: host.Waker,
) -> ^Worker(Req, Res) {
	w := new(Worker(Req, Res))
	w.queue = make([dynamic]Req)
	w.order = order
	w.run, w.free_request, w.free_result = run, free_request, free_result
	host.inbox_init(&w.inbox, waker)
	loop: proc(w: ^Worker(Req, Res)) = worker_loop
	w.thread = thread.create_and_start_with_poly_data(w, loop, init_context = context)
	if w.thread == nil {
		worker_free(w)
		return nil
	}
	return w
}

// Cancels the running request, joins the thread and frees everything, queued requests included. Accepts nil.
worker_destroy :: proc(w: ^Worker($Req, $Res)) {
	if w == nil {return}
	sync.mutex_lock(&w.mutex)
	w.stop = true
	sync.atomic_store(&w.cancel, true)
	sync.cond_signal(&w.cond)
	sync.mutex_unlock(&w.mutex)
	thread.join(w.thread)
	thread.destroy(w.thread)
	worker_free(w)
}

// Queues `request`, which the worker takes over, and clears a cancel, so it runs.
worker_submit :: proc(w: ^Worker($Req, $Res), request: Req) {
	sync.mutex_lock(&w.mutex)
	append(&w.queue, request)
	sync.atomic_store(&w.cancel, false)
	sync.cond_signal(&w.cond)
	sync.mutex_unlock(&w.mutex)
}

// Stops the running request, and makes those still queued stop as they start.
worker_cancel :: proc(w: ^Worker($Req, $Res)) {
	sync.atomic_store(&w.cancel, true)
}

// Posts a result from `run`, on the worker thread; the UI takes it over, or it is freed when it cannot.
worker_post :: proc(w: ^Worker($Req, $Res), result: Res) {
	result := result
	if host.inbox_push(&w.inbox, result) != nil {w.free_result(&result)}
}

// Moves the posted results to the end of `out`; false when there were none.
worker_take :: proc(w: ^Worker($Req, $Res), out: ^[dynamic]Res) -> bool {
	if !host.inbox_pending(&w.inbox) {return false}
	return host.inbox_take(&w.inbox, out) == nil
}

@(private = "file")
worker_loop :: proc(w: ^Worker($Req, $Res)) {
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 64 * runtime.Kilobyte, runtime.heap_allocator())
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)

	for {
		sync.mutex_lock(&w.mutex)
		for len(w.queue) == 0 && !w.stop {sync.cond_wait(&w.cond, &w.mutex)}
		if w.stop {
			sync.mutex_unlock(&w.mutex)
			return
		}
		request := pop_front(&w.queue) if w.order == .Fifo else pop(&w.queue)
		sync.mutex_unlock(&w.mutex)

		w.run(w, &request)
		w.free_request(&request)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
worker_free :: proc(w: ^Worker($Req, $Res)) {
	for &request in w.queue {w.free_request(&request)}
	delete(w.queue)
	host.inbox_destroy(&w.inbox, w.free_result)
	free(w)
}

/*
A run-once background task: task_start runs one request on a Worker of its own, and task_poll hands its
result over once, then joins the thread and lets the worker go. Idle (the zero value) until started and
again once its result is taken.
*/
Task :: struct($Req, $Res: typeid) {
	worker: ^Worker(Task_Run(Req, Res), Res),
}

// The request with what runs it and what frees it (nil when it owns nothing).
Task_Run :: struct($Req, $Res: typeid) {
	request:      Req,
	run:          proc(request: ^Req) -> Res,
	free_request: proc(request: ^Req),
}

/*
Runs `request` with `run` on a thread of its own; `t` must be idle. The task takes `request` over and frees
it with `free_request` (nil when it owns nothing); a result that is never taken is freed with
`free_result`. False, the request freed, when the thread could not start.
*/
@(require_results)
task_start :: proc(
	t: ^Task($Req, $Res),
	request: Req,
	run: proc(request: ^Req) -> Res,
	free_request: proc(request: ^Req),
	free_result: proc(result: ^Res),
	waker: host.Waker,
) -> bool {
	assert(t.worker == nil)
	task_run: proc(w: ^Worker(Task_Run(Req, Res), Res), r: ^Task_Run(Req, Res)) = task_run_request
	task_free: proc(r: ^Task_Run(Req, Res)) = task_free_request
	// One request runs, so the queue order does not matter.
	t.worker = worker_create(Task_Run(Req, Res), Res, task_run, task_free, free_result, .Fifo, waker)
	if t.worker == nil {
		r := Task_Run(Req, Res){request, run, free_request}
		task_free_request(&r)
		return false
	}
	worker_submit(t.worker, Task_Run(Req, Res){request, run, free_request})
	return true
}

task_running :: proc(t: ^Task($Req, $Res)) -> bool {
	return t.worker != nil
}

// The task's result once it has come: the caller owns it, and the task is idle again.
task_poll :: proc(t: ^Task($Req, $Res)) -> (result: Res, ok: bool) {
	if t.worker == nil {return}
	results := make([dynamic]Res, context.temp_allocator)
	if !worker_take(t.worker, &results) {return}
	worker_destroy(t.worker)
	t.worker = nil
	return results[0], true
}

// Waits for a task still running and frees it, an untaken result included. Accepts an idle task.
task_destroy :: proc(t: ^Task($Req, $Res)) {
	worker_destroy(t.worker)
	t.worker = nil
}

@(private = "file")
task_run_request :: proc(w: ^Worker(Task_Run($Req, $Res), Res), r: ^Task_Run(Req, Res)) {
	worker_post(w, r.run(&r.request))
}

@(private = "file")
task_free_request :: proc(r: ^Task_Run($Req, $Res)) {
	if r.free_request != nil {r.free_request(&r.request)}
}
