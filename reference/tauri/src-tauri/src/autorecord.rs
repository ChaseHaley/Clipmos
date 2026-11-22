//! Auto-record controller: decides when the rolling buffer is started or stopped on the
//! user's behalf while a watched game runs. Every transition lives here so the background
//! loop and the manual Record/Stop commands agree on who owns the current recording.

/// Who owns the current OBS recording, from the auto-recorder's point of view.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AutoRecord {
    /// Not managing a recording. OBS may still be recording because the user started it.
    #[default]
    Idle,
    /// We started the rolling buffer because a watched game is running.
    Recording,
    /// We started the buffer and the game has exited; stop once the grace period elapses.
    GameExited { secs_without_game: u64 },
    /// The user stopped recording while a watched game was running; don't restart until it exits.
    Suppressed,
}

/// Side effect the background loop must perform for a transition.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    None,
    StartRecording,
    StopRecording,
}

/// What the background loop observed on one tick.
#[derive(Debug, Clone, Copy)]
pub struct Observation {
    pub enabled: bool,
    pub game_running: bool,
    pub obs_recording: bool,
    pub elapsed_secs: u64,
    pub stop_delay_secs: u64,
}

impl AutoRecord {
    /// True while the current recording was started by the auto-recorder rather than the user.
    pub fn owns_recording(self) -> bool {
        matches!(self, Self::Recording | Self::GameExited { .. })
    }

    /// Whether the loop should make sure OBS is connected (launching it if needed) this tick.
    pub fn wants_obs(self, enabled: bool, game_running: bool) -> bool {
        enabled && game_running && self != Self::Suppressed
    }

    /// Next state and the action that gets there. The caller keeps the old state if the action fails.
    pub fn tick(self, o: Observation) -> (Self, Action) {
        use AutoRecord::*;
        if !o.enabled {
            // Disabling hands any running recording over to the user.
            return (Idle, Action::None);
        }
        if o.game_running {
            return match self {
                Suppressed => (Suppressed, Action::None),
                // The user was already recording before the game started; leave it alone.
                Idle if o.obs_recording => (Idle, Action::None),
                _ if o.obs_recording => (Recording, Action::None),
                _ => (Recording, Action::StartRecording),
            };
        }
        let waited = match self {
            Recording => 0,
            GameExited { secs_without_game } => secs_without_game,
            Idle | Suppressed => return (Idle, Action::None),
        };
        if !o.obs_recording {
            return (Idle, Action::None);
        }
        let secs_without_game = waited + o.elapsed_secs;
        if secs_without_game >= o.stop_delay_secs {
            (Idle, Action::StopRecording)
        } else {
            (GameExited { secs_without_game }, Action::None)
        }
    }

    /// The user pressed Record: they own the recording, so auto-stop must not touch it.
    pub fn on_manual_start(self) -> Self {
        Self::Idle
    }

    /// The user pressed Stop: don't restart for the game that is running now.
    pub fn on_manual_stop(self) -> Self {
        Self::Suppressed
    }

    /// Auto-record was switched back on: forget an earlier manual stop.
    pub fn on_enabled(self) -> Self {
        match self {
            Self::Suppressed => Self::Idle,
            other => other,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn obs(game_running: bool, obs_recording: bool) -> Observation {
        Observation {
            enabled: true,
            game_running,
            obs_recording,
            elapsed_secs: 3,
            stop_delay_secs: 6,
        }
    }

    #[test]
    fn stops_only_after_grace_period_and_cancels_if_game_returns() {
        let (s, a) = AutoRecord::Idle.tick(obs(true, false));
        assert_eq!((s, a), (AutoRecord::Recording, Action::StartRecording));

        let (s, a) = s.tick(obs(false, true));
        assert_eq!((s, a), (AutoRecord::GameExited { secs_without_game: 3 }, Action::None));
        let (s, a) = s.tick(obs(true, true));
        assert_eq!((s, a), (AutoRecord::Recording, Action::None));

        let (s, _) = s.tick(obs(false, true));
        let (s, a) = s.tick(obs(false, true));
        assert_eq!((s, a), (AutoRecord::Idle, Action::StopRecording));
    }

    #[test]
    fn manual_stop_suppresses_until_game_exits() {
        let s = AutoRecord::Recording.on_manual_stop();
        assert_eq!(s.tick(obs(true, false)), (AutoRecord::Suppressed, Action::None));
        assert!(!s.wants_obs(true, true));

        let (s, _) = s.tick(obs(false, false));
        assert_eq!(s.tick(obs(true, false)), (AutoRecord::Recording, Action::StartRecording));
    }

    #[test]
    fn never_auto_stops_a_recording_the_user_started() {
        let s = AutoRecord::Recording.on_manual_start();
        let (s, a) = s.tick(obs(true, true));
        assert_eq!((s, a), (AutoRecord::Idle, Action::None));
        assert_eq!(s.tick(obs(false, true)), (AutoRecord::Idle, Action::None));
    }
}
