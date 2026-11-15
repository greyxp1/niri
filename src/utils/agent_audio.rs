//! Silent audio for applications started by agents.
//!
//! They connect to a private PipeWire server whose only device is a null sink. Routing them on the
//! user's server is not reliable: `PULSE_SINK` is ignored by clients that open the default device
//! by name, and moved or muted streams are remembered for the user's own instances of the
//! application.

use std::fs::{self, DirBuilder};
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};
use std::{env, process, thread};

use anyhow::{bail, ensure};

use super::spawning::restore_nofile_rlimit;

/// The policy profile links streams without opening any hardware.
const SERVER_CONFIG: &str = r#"
context.properties = { core.daemon = true, core.name = pipewire-0 }
context.spa-libs = {
    audio.convert.* = audioconvert/libspa-audioconvert
    support.* = support/libspa-support
}
context.modules = [
    { name = libpipewire-module-protocol-native }
    { name = libpipewire-module-metadata }
    { name = libpipewire-module-client-node }
    { name = libpipewire-module-access }
    { name = libpipewire-module-adapter }
    { name = libpipewire-module-link-factory }
    { name = libpipewire-module-protocol-pulse
        args = { server.dbus-name = "", server.address = [ "unix:native" ] } }
]
context.objects = [
    { factory = adapter
        args = {
            factory.name = support.null-audio-sink
            node.name = niri-agent-silent
            node.description = "Silent output"
            media.class = Audio/Sink
            audio.position = [ FL FR ]
        } }
]
context.exec = [ { path = "@wireplumber@", args = "-p policy" } ]
"#;

pub struct AgentAudio {
    directory: PathBuf,
    server: Option<Child>,
}

impl AgentAudio {
    pub fn new() -> Self {
        let runtime = env::var_os("XDG_RUNTIME_DIR").map_or_else(env::temp_dir, PathBuf::from);
        Self {
            directory: runtime.join(format!("niri-agent-audio-{}", process::id())),
            server: None,
        }
    }

    /// Returns the environment that directs a client to the silent server, starting it if needed.
    ///
    /// If the server cannot start, clients find no audio server instead of reaching the user's.
    pub fn environment(&mut self) -> [(&'static str, String); 3] {
        let running = self
            .server
            .as_mut()
            .is_some_and(|server| matches!(server.try_wait(), Ok(None)));
        if !running {
            if let Err(err) = self.start() {
                warn!("error starting silent audio server for agents: {err:?}");
                self.stop();
            }
        }
        let directory = self.directory.display();
        [
            ("PIPEWIRE_REMOTE", format!("{directory}/pipewire-0")),
            ("PULSE_SERVER", format!("unix:{directory}/pulse/native")),
            // The user's speech service would speak on the user's output, and it cannot be
            // redirected.
            ("SPEECHD_ADDRESS", "disabled:".to_owned()),
        ]
    }

    fn start(&mut self) -> anyhow::Result<()> {
        self.stop();
        DirBuilder::new().mode(0o700).create(&self.directory)?;
        let config = self.directory.join("audio.conf");
        let wireplumber = option_env!("NIRI_MCP_WIREPLUMBER").unwrap_or("wireplumber");
        fs::write(&config, SERVER_CONFIG.replace("@wireplumber@", wireplumber))?;

        let mut command = Command::new(option_env!("NIRI_MCP_PIPEWIRE").unwrap_or("pipewire"));
        command
            .arg("-c")
            .arg(config)
            // Keep the server and WirePlumber away from the user's sockets, settings, saved volumes
            // and media players.
            .env("XDG_RUNTIME_DIR", &self.directory)
            .env("XDG_CONFIG_HOME", &self.directory)
            .env("XDG_STATE_HOME", &self.directory)
            .env("DBUS_SESSION_BUS_ADDRESS", "disabled:")
            .env_remove("PIPEWIRE_REMOTE")
            .env_remove("PIPEWIRE_RUNTIME_DIR")
            .env_remove("PULSE_RUNTIME_PATH")
            .stdin(Stdio::null())
            .stdout(Stdio::null());
        unsafe {
            command.pre_exec(|| {
                restore_nofile_rlimit();
                // WirePlumber exits by itself when the server is gone.
                #[cfg(target_os = "linux")]
                libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM);
                super::signals::unblock_all()
            });
        }
        let server = self.server.insert(command.spawn()?);

        // The PulseAudio socket is created last.
        let socket = self.directory.join("pulse/native");
        let deadline = Instant::now() + Duration::from_secs(2);
        while !socket.exists() {
            if let Some(status) = server.try_wait()? {
                bail!("server exited: {status}");
            }
            ensure!(Instant::now() < deadline, "server did not become ready");
            thread::sleep(Duration::from_millis(5));
        }
        Ok(())
    }

    fn stop(&mut self) {
        if let Some(mut server) = self.server.take() {
            let _ = server.kill();
            let _ = server.wait();
        }
        let _ = fs::remove_dir_all(&self.directory);
    }
}

impl Drop for AgentAudio {
    fn drop(&mut self) {
        self.stop();
    }
}
