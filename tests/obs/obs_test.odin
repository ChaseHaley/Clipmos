package obs_test

import "core:crypto/sha2"
import "core:encoding/base64"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "clipmos:obs"
import fake_obs "../support/fake_obs"

// Every test runs its own fake OBS on a loopback port the system picks; nothing here touches a real OBS.

@(private = "file")
HOST :: "127.0.0.1"
@(private = "file")
PASSWORD :: "hunter2 with spaces"

// Starts a fake OBS and connects a client to it; the caller ends with finish.
@(private = "file")
open :: proc(
	t: ^testing.T,
	server: ^fake_obs.Server,
	client: ^obs.Client,
	password := "",
	loc := #caller_location,
) -> bool {
	port, started := fake_obs.start(server, password)
	if !testing.expect(t, started, "the fake OBS did not start", loc = loc) {
		return false
	}
	err := obs.client_connect(client, HOST, port, password)
	return testing.expectf(t, err == .None, "connect failed: %v (%s)", err, client.status.last_error, loc = loc)
}

@(private = "file")
finish :: proc(server: ^fake_obs.Server, client: ^obs.Client) {
	obs.client_destroy(client)
	fake_obs.stop(server)
}

// Checks the fake's request log against `expected`, in order.
@(private = "file")
expect_log :: proc(t: ^testing.T, server: ^fake_obs.Server, expected: []string, loc := #caller_location) {
	log := fake_obs.request_log(server)
	defer fake_obs.log_destroy(log)
	joined_log := strings.join(log, ",")
	defer delete(joined_log)
	joined_expected := strings.join(expected, ",")
	defer delete(joined_expected)
	testing.expectf(
		t,
		joined_log == joined_expected,
		"requests were %q, not %q",
		joined_log,
		joined_expected,
		loc = loc,
	)
}

@(private = "file")
make_temp_dir :: proc(t: ^testing.T) -> (dir: string, ok: bool) {
	err: os.Error
	dir, err = os.make_directory_temp("", "clipmos_obs_test_*", context.allocator)
	return dir, testing.expectf(t, err == nil, "could not create a temp dir: %v", err)
}

@(private = "file")
remove_temp_dir :: proc(dir: string) {
	_ = os.remove_all(dir)
	delete(dir)
}

// base64(SHA-256(a + b)), computed here without the package's helper.
@(private = "file")
sha256_base64 :: proc(a, b: string) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)a)
	sha2.update(&ctx, transmute([]u8)b)
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&ctx, digest[:])
	return base64.encode(digest[:])
}

@(test)
auth_response_matches_the_protocol_vector :: proc(t: ^testing.T) {
	// The worked example from the obs-websocket protocol documentation.
	salt :: "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI="
	challenge :: "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY="
	documented := obs.auth_response("supersecretpassword", salt, challenge)
	defer delete(documented)
	testing.expect_value(t, documented, "1Ct943GAT+6YQUUX47Ia/ncufilbe6+oD6lY+5kaCu4=")

	secret := sha256_base64(PASSWORD, "salt-é")
	defer delete(secret)
	expected := sha256_base64(secret, "challenge")
	defer delete(expected)
	computed := obs.auth_response(PASSWORD, "salt-é", "challenge")
	defer delete(computed)
	testing.expect_value(t, computed, expected)
}

@(test)
connect_without_password_reads_the_record_status :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	testing.expect(t, obs.client_connected(&client))
	testing.expect(t, client.status.connected)
	testing.expect(t, !client.status.recording)
	testing.expect_value(t, client.status.record_timecode, "00:00:00.000")
	testing.expect_value(t, client.status.last_error, "")
	testing.expect_value(t, fake_obs.connections(&server), 1)
	expect_log(t, &server, {"GetRecordStatus"})
}

@(test)
connect_with_password_authenticates :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client, PASSWORD) {
		return
	}
	testing.expect(t, client.status.connected)
	expect_log(t, &server, {"GetRecordStatus"})
}

@(test)
connect_with_wrong_password_fails_auth :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	port, started := fake_obs.start(&server, PASSWORD)
	if !testing.expect(t, started) {
		return
	}
	err := obs.client_connect(&client, HOST, port, "wrong password")
	testing.expect_value(t, err, obs.Error.Auth)
	auth_error :: "OBS closed connection during authentication (check password)"
	testing.expect_value(t, client.status.last_error, auth_error)
	testing.expect(t, !obs.client_connected(&client))
	testing.expect(t, !client.status.connected)
	expect_log(t, &server, {})

	// A later connect with the right password works and clears the error.
	err = obs.client_connect(&client, HOST, port, PASSWORD)
	testing.expect_value(t, err, obs.Error.None)
	testing.expect_value(t, client.status.last_error, "")
	testing.expect_value(t, fake_obs.connections(&server), 2)
}

@(test)
requests_without_a_connection_fail :: proc(t: ^testing.T) {
	client: obs.Client
	defer obs.client_destroy(&client)
	testing.expect_value(t, obs.refresh_record_status(&client), obs.Error.None)
	testing.expect_value(t, obs.start_recording(&client, "unused"), obs.Error.Not_Connected)
	testing.expect_value(t, client.status.last_error, "Not connected to OBS")
	testing.expect_value(t, obs.stop_recording(&client), obs.Error.Not_Connected)
	testing.expect_value(t, obs.split_record_file(&client), obs.Error.Not_Connected)
	response, err := obs.client_request(&client, "GetRecordStatus", "")
	testing.expect_value(t, err, obs.Error.Not_Connected)
	testing.expect_value(t, response, "")
}

@(test)
raw_requests_return_response_data :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	response, err := obs.client_request(&client, "GetRecordStatus", "")
	defer delete(response)
	testing.expect_value(t, err, obs.Error.None)
	value, parse_err := json.parse_string(response)
	defer json.destroy_value(value)
	testing.expect_value(t, parse_err, json.Error.None)
	fields, _ := value.(json.Object)
	active, has_active := fields["outputActive"].(json.Boolean)
	testing.expect(t, has_active && !active, "outputActive missing or true")

	// A request without responseData answers "".
	dir, made := make_temp_dir(t)
	if !made {
		return
	}
	defer remove_temp_dir(dir)
	data := strings.concatenate({`{"recordDirectory":"`, dir, `"}`})
	defer delete(data)
	escaped, _ := strings.replace_all(data, `\`, `\\`)
	defer delete(escaped)
	empty, empty_err := obs.client_request(&client, "SetRecordDirectory", escaped)
	testing.expect_value(t, empty_err, obs.Error.None)
	testing.expect_value(t, empty, "")
	recorded := fake_obs.record_directory(&server)
	defer delete(recorded)
	testing.expect_value(t, recorded, dir)

	unknown, unknown_err := obs.client_request(&client, "NoSuchRequest", "")
	testing.expect_value(t, unknown_err, obs.Error.Request_Failed)
	testing.expect_value(t, unknown, "")
	testing.expect_value(t, client.status.last_error, "OBS error 204: Your request type is not valid.")
	testing.expect(t, obs.client_connected(&client))
}

@(test)
request_timeout_leaves_the_client_usable :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	fake_obs.set_reply_delay(&server, 400 * time.Millisecond)
	response, err := obs.client_request(&client, "GetRecordStatus", "", 100 * time.Millisecond)
	testing.expect_value(t, err, obs.Error.Timeout)
	testing.expect_value(t, response, "")
	testing.expect_value(t, client.status.last_error, "OBS request 'GetRecordStatus' timed out")
	testing.expect(t, obs.client_connected(&client))
	testing.expect(t, client.status.connected)

	// The late reply to the timed-out request arrives first and is skipped.
	fake_obs.set_reply_delay(&server, 0)
	testing.expect_value(t, obs.refresh_record_status(&client), obs.Error.None)
	testing.expect(t, client.status.connected)
	expect_log(t, &server, {"GetRecordStatus", "GetRecordStatus", "GetRecordStatus"})
}

@(test)
start_and_stop_are_idempotent :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	root, made := make_temp_dir(t)
	if !made {
		return
	}
	defer remove_temp_dir(root)
	// Backslashes and non-ASCII text both need care in the JSON request; quotes are not valid in Windows names.
	buffer_dir := strings.concatenate({root, `\buffer dir é`})
	defer delete(buffer_dir)
	other_dir := strings.concatenate({root, `\other`})
	defer delete(other_dir)

	testing.expect_value(t, obs.start_recording(&client, buffer_dir), obs.Error.None)
	testing.expect(t, client.status.recording)
	testing.expect(t, fake_obs.recording(&server))
	testing.expect(t, os.is_dir(buffer_dir), "start_recording did not create the buffer directory")
	directory := fake_obs.record_directory(&server)
	testing.expect_value(t, directory, buffer_dir)
	delete(directory)

	// Starting again changes nothing: OBS refuses the new directory while recording, quietly.
	testing.expect_value(t, obs.start_recording(&client, other_dir), obs.Error.None)
	testing.expect(t, client.status.recording)
	testing.expect_value(t, client.status.last_error, "")
	directory = fake_obs.record_directory(&server)
	testing.expect_value(t, directory, buffer_dir)
	delete(directory)

	testing.expect_value(t, obs.stop_recording(&client), obs.Error.None)
	testing.expect(t, !client.status.recording)
	testing.expect(t, !fake_obs.recording(&server))
	testing.expect_value(t, obs.stop_recording(&client), obs.Error.None)
	testing.expect(t, !client.status.recording)

	expect_log(
		t,
		&server,
		{
			"GetRecordStatus",
			"SetRecordDirectory", "GetRecordStatus", "StartRecord", "GetRecordStatus",
			"SetRecordDirectory", "GetRecordStatus", "GetRecordStatus",
			"GetRecordStatus", "StopRecord", "GetRecordStatus",
			"GetRecordStatus", "GetRecordStatus",
		},
	)
}

@(test)
failed_start_reports_the_obs_error :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	root, made := make_temp_dir(t)
	if !made {
		return
	}
	defer remove_temp_dir(root)

	fake_obs.set_start_fails(&server, 1)
	testing.expect_value(t, obs.start_recording(&client, root), obs.Error.Request_Failed)
	testing.expect_value(t, client.status.last_error, "OBS error 702: " + fake_obs.START_FAILED_COMMENT)
	testing.expect(t, !client.status.recording)
	testing.expect(t, obs.client_connected(&client))

	testing.expect_value(t, obs.start_recording(&client, root), obs.Error.None)
	testing.expect(t, client.status.recording)
}

@(test)
split_fails_when_obs_does_not_support_it :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	root, made := make_temp_dir(t)
	if !made {
		return
	}
	defer remove_temp_dir(root)
	testing.expect_value(t, obs.start_recording(&client, root), obs.Error.None)

	testing.expect_value(t, obs.split_record_file(&client), obs.Error.None)
	fake_obs.set_split_supported(&server, false)
	testing.expect_value(t, obs.split_record_file(&client), obs.Error.Request_Failed)
	testing.expect_value(t, client.status.last_error, "OBS error 702: " + fake_obs.SPLIT_UNSUPPORTED_COMMENT)
	testing.expect(t, obs.client_connected(&client))
	testing.expect(t, client.status.recording)
}

@(test)
dropped_connection_resets_the_status :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	root, made := make_temp_dir(t)
	if !made {
		return
	}
	defer remove_temp_dir(root)
	testing.expect_value(t, obs.start_recording(&client, root), obs.Error.None)
	testing.expect(t, client.status.recording)
	testing.expect(t, client.status.record_timecode != "")

	fake_obs.drop_connection(&server)
	err := obs.split_record_file(&client)
	testing.expectf(t, err == .Closed, "a request on a dropped connection returned %v", err)
	testing.expect(t, !obs.client_connected(&client))
	testing.expect(t, !client.status.connected)
	testing.expect(t, !client.status.recording)
	testing.expect(t, !client.status.recording_paused)
	testing.expect_value(t, client.status.record_timecode, "")
	testing.expect(t, client.status.last_error != "")

	testing.expect_value(t, obs.stop_recording(&client), obs.Error.Not_Connected)
	testing.expect_value(t, client.status.last_error, "Not connected to OBS")

	// OBS kept recording; a reconnect sees that and can stop it.
	port_err := obs.client_connect(&client, HOST, fake_obs.listen_port(&server), "")
	testing.expect_value(t, port_err, obs.Error.None)
	testing.expect_value(t, fake_obs.connections(&server), 2)
	testing.expect(t, client.status.recording)
	testing.expect_value(t, obs.stop_recording(&client), obs.Error.None)
	testing.expect(t, !fake_obs.recording(&server))
}

@(test)
disconnect_resets_the_status :: proc(t: ^testing.T) {
	server: fake_obs.Server
	client: obs.Client
	defer finish(&server, &client)
	if !open(t, &server, &client) {
		return
	}
	obs.client_disconnect(&client)
	testing.expect(t, !obs.client_connected(&client))
	testing.expect(t, !client.status.connected)
	testing.expect_value(t, client.status.record_timecode, "")
	testing.expect_value(t, client.status.last_error, "")
}

@(test)
launch_reports_a_missing_executable :: proc(t: ^testing.T) {
	root, made := make_temp_dir(t)
	if !made {
		return
	}
	defer remove_temp_dir(root)
	exe := strings.concatenate({root, `\obs64.exe`})
	defer delete(exe)
	message, ok := obs.launch_obs(exe, 4455, false)
	defer delete(message)
	testing.expect(t, !ok)
	expected := strings.concatenate({"OBS executable not found at: ", exe})
	defer delete(expected)
	testing.expect_value(t, message, expected)
}

@(test)
obs_process_names :: proc(t: ^testing.T) {
	testing.expect(t, obs.is_obs_process("obs64.exe"))
	testing.expect(t, obs.is_obs_process("obs32.exe"))
	testing.expect(t, !obs.is_obs_process("obs.exe"))
	testing.expect(t, !obs.is_obs_process("obs64.exe.bak"))
	testing.expect(t, !obs.is_obs_process("cs2.exe"))
}
