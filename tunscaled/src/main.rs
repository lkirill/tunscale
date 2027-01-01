mod channel;
mod ingress;
mod installed;
mod lab;
mod mesh;
mod network;
mod openvpn;
mod outbound;
mod profiles;
mod service;

use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    task::JoinHandle,
    time::timeout,
};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroize;

const LIMIT: u64 = 2 << 20;
type View = Arc<Mutex<Value>>;
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct Login {
    #[serde(default)]
    interactive: bool,
    auth_key: Option<String>,
    control: Option<String>,
    #[serde(default)]
    dns: bool,
    #[serde(default)]
    routes: bool,
    username: Option<String>,
    password: Option<String>,
    otp: Option<String>,
}
impl Drop for Login {
    fn drop(&mut self) {
        self.auth_key.zeroize();
        self.password.zeroize();
        self.otp.zeroize();
    }
}

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    Status,
    SaveProfile {
        profile: String,
        config: String,
        replace: bool,
    },
    RemoveProfile {
        profile: String,
    },
    Shutdown,
    Disconnect,
    Wake,
    Configure {
        change: mesh::Change,
    },
    Up {
        vpn: Vpn,
        profile: Option<String>,
        server_number: Option<usize>,
        #[serde(default)]
        login: Login,
    },
    Answer {
        prompt_id: u64,
        profile: String,
        login: Login,
    },
    Down {
        vpn: Vpn,
    },
}
#[derive(Deserialize, Clone, Copy)]
#[serde(rename_all = "lowercase")]
enum Vpn {
    Tailscale,
    Openvpn,
}
#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Service(u32, Option<[u8; 20]>),
    Userspace,
    Lab,
    Native,
}
impl Mode {
    fn native(self) -> bool {
        matches!(self, Self::Native | Self::Service(..))
    }
}
#[derive(Default)]
struct Attempts {
    selected: Option<usize>,
    order: Vec<usize>,
    stats: Option<Arc<vpn_core::TunnelStats>>,
}
type AttemptLog = Arc<Mutex<Attempts>>;
struct Session {
    attempts: AttemptLog,
    view: View,
    cancel: CancellationToken,
    wake: Arc<tokio::sync::Notify>,
    task: Option<JoinHandle<()>>,
    prompts: Arc<openvpn::Prompts>,
    settings: Option<tokio::sync::mpsc::Sender<mesh::Update>>,
}
impl Session {
    fn new() -> Self {
        Self {
            attempts: Default::default(),
            view: Arc::new(Mutex::new(json!({"state":"down"}))),
            cancel: CancellationToken::new(),
            wake: Arc::default(),
            task: None,
            prompts: Arc::default(),
            settings: None,
        }
    }
    fn status(&self) -> Value {
        let mut v = self.view.lock().unwrap().clone();
        let log = self.attempts.lock().unwrap();
        if v["profile"].is_string() {
            v["selected_server"] = json!(log.selected);
            if let Some(stats) = &log.stats {
                let tried = stats
                    .openvpn_remote
                    .load(std::sync::atomic::Ordering::Relaxed)
                    as usize;
                v["server_attempts"] = json!(&log.order[..tried.min(log.order.len())]);
            }
        }
        if self.task.as_ref().is_some_and(|t| t.is_finished())
            && matches!(v["state"].as_str(), Some("up" | "connecting" | "waiting"))
        {
            return json!({"state":"failed","error":"worker stopped"});
        }
        v
    }
    fn start(
        &mut self,
        vpn: Vpn,
        profile: Option<String>,
        login: Login,
        mode: Mode,
        selected: Option<usize>,
    ) -> Result<()> {
        ensure!(
            self.task.as_ref().is_none_or(|t| t.is_finished()),
            "already active"
        );
        self.attempts = Arc::new(Mutex::new(Attempts {
            selected,
            ..Default::default()
        }));
        let attempts = self.attempts.clone();
        self.cancel = CancellationToken::new();
        self.prompts = Arc::default();
        let prompts = self.prompts.clone();
        self.wake = Arc::default();
        let (cancel, wake, view) = (self.cancel.clone(), self.wake.clone(), self.view.clone());
        *view.lock().unwrap() = match vpn {
            Vpn::Tailscale => json!({"state":"connecting"}),
            Vpn::Openvpn => json!({"state":"connecting","profile":profile}),
        };
        let (tx, rx) = tokio::sync::mpsc::channel(1);
        self.settings = matches!(vpn, Vpn::Tailscale).then_some(tx);
        self.task = Some(tokio::spawn(async move {
            let result = match vpn {
                Vpn::Tailscale => mesh::run(mode, login, &view, &cancel, &wake, rx).await,
                Vpn::Openvpn => {
                    openvpn::run(
                        mode,
                        profile.clone(),
                        login,
                        &view,
                        &cancel,
                        &wake,
                        prompts,
                        attempts,
                    )
                    .await
                }
            };
            // Only report the stage, never backend errors containing secrets.
            let state = match result {
                Ok(()) => json!({"state":"down"}),
                Err(e) if e.is::<openvpn::FreshLogin>() => {
                    json!({"state":"needs_login","profile":e.downcast_ref::<openvpn::FreshLogin>().unwrap().0})
                }
                Err(e) if matches!(vpn, Vpn::Openvpn) => {
                    json!({"state":"failed","error":e.to_string(),"profile":profile})
                }
                Err(e) => json!({"state":"failed","error":e.to_string()}),
            };
            *view.lock().unwrap() = state;
        }));
        Ok(())
    }
    async fn stop(&mut self) {
        self.cancel.cancel();
        self.settings = None;
        if let Some(task) = self.task.take() {
            let _ = task.await;
        }
        *self.view.lock().unwrap() = json!({"state":"down"});
    }
}
struct Daemon {
    profiles: profiles::Catalog,
    mode: Mode,
    mesh: Session,
    vpn: Session,
}
impl Daemon {
    fn check_edit(&self, profile: &str) -> Result<()> {
        ensure!(
            matches!(self.mode, Mode::Service(..) | Mode::Lab),
            "Profile management unavailable"
        );
        ensure!(
            self.vpn.task.as_ref().is_none_or(|t| t.is_finished())
                || self.vpn.status()["profile"] != profile,
            "Disconnect the profile before editing it."
        );
        Ok(())
    }
    fn wake(&self) {
        self.mesh.wake.notify_one();
        self.vpn.wake.notify_one();
    }
    fn snapshot(&self) -> Value {
        let m = self.mesh.status();
        let v = self.vpn.status();
        json!({"profiles":self.profiles.ids,"profile_servers":self.profiles.servers,"api":1,"pid":std::process::id(),"native":self.mode.native(),
            "overlaps":network::overlaps(&m,&v),"tailscale":m,"openvpn":v})
    }
    fn slot(&mut self, vpn: Vpn) -> &mut Session {
        match vpn {
            Vpn::Tailscale => &mut self.mesh,
            Vpn::Openvpn => &mut self.vpn,
        }
    }
    async fn handle(&mut self, req: Request) -> Result<bool> {
        let mode = self.mode;
        match req {
            Request::Status => (),
            Request::SaveProfile {
                profile,
                config,
                replace,
            } => {
                let data = zeroize::Zeroizing::new(config);
                self.check_edit(&profile)?;
                profiles::save(&profile, &data, replace)?;
                self.profiles = profiles::list()?;
            }
            Request::RemoveProfile { profile } => {
                self.check_edit(&profile)?;
                profiles::remove(&profile)?;
                self.profiles = profiles::list()?;
            }
            Request::Up {
                vpn,
                profile,
                login,
                server_number,
            } => {
                if let Some(number) = server_number {
                    let info = profile
                        .as_ref()
                        .and_then(|id| self.profiles.servers.get(id));
                    ensure!(
                        matches!(vpn, Vpn::Openvpn)
                            && info.is_some_and(|s| (1..=s.count).contains(&number)),
                        "Invalid profile server"
                    );
                }
                self.slot(vpn)
                    .start(vpn, profile, login, mode, server_number)?;
            }
            Request::Answer {
                prompt_id,
                profile,
                login,
            } => {
                self.vpn
                    .prompts
                    .answer(&self.vpn.view, prompt_id, &profile, login)?;
            }
            Request::Down { vpn } => self.slot(vpn).stop().await,
            Request::Wake => self.wake(),
            Request::Configure { change } => {
                let clear = matches!(change, mesh::Change::ClearExit);
                ensure!(
                    clear || self.mesh.status()["state"] == "up",
                    "Tailscale is not connected."
                );
                let tx = self
                    .mesh
                    .settings
                    .as_ref()
                    .context("Tailscale is stopped.")?;
                let (reply, result) = tokio::sync::oneshot::channel();
                tx.try_send((change, reply))
                    .map_err(|_| anyhow::anyhow!("Tailscale is unavailable."))?;
                timeout(Duration::from_secs(9), result)
                    .await
                    .context("Settings timed out. Check the current selection.")?
                    .context("Tailscale stopped during the update.")??;
            }
            Request::Disconnect => {
                tokio::join!(self.mesh.stop(), self.vpn.stop());
            }
            Request::Shutdown => {
                ensure!(
                    !matches!(mode, Mode::Service(..)),
                    "The service is managed by launchd."
                );
                return Ok(true);
            }
        }
        Ok(false)
    }
}
async fn read_request(s: &mut UnixStream) -> Result<Request> {
    let mut line = zeroize::Zeroizing::new(Vec::new());
    BufReader::new(s.take(LIMIT))
        .read_until(b'\n', &mut line)
        .await?;
    ensure!(
        line.last() == Some(&b'\n'),
        "missing newline or oversized request"
    );
    Ok(serde_json::from_slice(&line)?)
}
struct SocketGuard(String);
impl Drop for SocketGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}
async fn serve(mode: Mode, uid: u32) -> Result<()> {
    ensure!(
        (uid == 0) == mode.native(),
        "only serve-vm and serve-service require root; normal modes must run unprivileged"
    );
    ensure!(
        std::env::var("TS_RS_EXPERIMENT").as_deref() == Ok("this_is_unstable_software"),
        "experimental engine opt-in required"
    );
    // A directory lock survives socket replacement and is released on process exit.
    let lock = fs::File::open(".")?;
    lock.try_lock().context("state directory already in use")?;
    profiles::init(mode)?;
    let (path, owner) = match mode {
        Mode::Service(user, _) => (format!("/var/run/net.tunscale.tunscaled-{user}.sock"), user),
        _ => ("control.sock".to_owned(), uid),
    };
    if let Ok(meta) = fs::symlink_metadata(&path) {
        ensure!(
            meta.file_type().is_socket() && (meta.uid() == owner || meta.uid() == uid),
            "unsafe socket"
        );
        fs::remove_file(&path)?;
    }
    let listener = UnixListener::bind(&path)?;
    let _guard = SocketGuard(path.clone());
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
    if owner != uid {
        std::os::unix::fs::chown(&path, Some(owner), None)?;
    }
    let mut d = Daemon {
        mode,
        profiles: profiles::list()?,
        mesh: Session::new(),
        vpn: Session::new(),
    };
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut tick = tokio::time::interval(Duration::from_secs(2));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut last = SystemTime::now();
    let (tx, mut rx) = tokio::sync::mpsc::channel(16);
    let clients = Arc::new(tokio::sync::Semaphore::new(16));
    loop {
        tokio::select! {
            _=term.recv()=>break,
            _=tokio::signal::ctrl_c()=>break,
            _=tick.tick()=>{
                if let Mode::Service(user,None)=mode && service::console()!=Some(user) {break}
                if last.elapsed().is_ok_and(|t|t.as_secs()>10){d.wake()}
                last=SystemTime::now();
            }
            incoming=listener.accept()=>{
                let Ok((mut stream,_))=incoming else {tokio::time::sleep(Duration::from_millis(100)).await;continue};
                let Ok(peer)=stream.peer_cred() else {continue};
                if peer.uid()!=owner{continue}
                if let Mode::Service(_,pin)=mode && !service::trusted(&stream,pin.as_ref()) {continue}
                let Ok(permit)=clients.clone().try_acquire_owned() else {continue};
                let tx=tx.clone();
                tokio::spawn(async move {
                    let _permit=permit;
                    let req=timeout(Duration::from_secs(3),read_request(&mut stream)).await.ok().and_then(Result::ok);
                    let _=tx.send((stream,req)).await;
                });
            }
            Some((mut stream,req))=rx.recv()=>{
                let result=match req{Some(cmd)=>d.handle(cmd).await,None=>Err(anyhow::anyhow!("invalid request"))};
                let reply=match &result{Ok(_)=>json!({"ok":true,"status":d.snapshot()}),Err(e)=>json!({"ok":false,"error":e.to_string()})};
                let _=timeout(Duration::from_secs(1),stream.write_all(format!("{reply}\n").as_bytes())).await;
                if matches!(result,Ok(true)){break}
            }
        }
    }
    tokio::join!(d.mesh.stop(), d.vpn.stop());
    Ok(())
}
#[tokio::main(flavor = "multi_thread", worker_threads = 4)]
async fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let cmd = args
        .next()
        .context("tunscaled serve|serve-vm|serve-lab|status|request|shutdown DIR")?;
    if cmd == "serve-service" {
        return service::start(args).await;
    }
    let dir = PathBuf::from(args.next().context("state directory required")?);
    ensure!(args.next().is_none(), "unexpected arguments");
    let uid = unsafe { libc::geteuid() };
    unsafe {
        libc::umask(0o077);
    }
    std::env::set_current_dir(dir)?;
    let meta = fs::metadata(".")?;
    ensure!(
        meta.uid() == uid && meta.mode() & 0o077 == 0,
        "private state directory (0700) required"
    );
    let mut request = zeroize::Zeroizing::new(String::new());
    match cmd.as_str() {
        "serve" => return serve(Mode::Userspace, uid).await,
        "serve-lab" => return serve(Mode::Lab, uid).await,
        "serve-vm" => return serve(Mode::Native, uid).await,
        "request" => {
            tokio::io::stdin()
                .take(LIMIT)
                .read_to_string(&mut request)
                .await?;
            ensure!(request.len() < LIMIT as usize, "request too long");
        }
        "status" | "shutdown" => *request = json!({"cmd":cmd}).to_string(),
        _ => bail!("unknown command"),
    }
    let mut s = UnixStream::connect("control.sock").await?;
    ensure!(s.peer_cred()?.uid() == uid, "wrong owner");
    s.write_all(request.trim().as_bytes()).await?;
    s.write_all(b"\n").await?;
    let mut reply = String::new();
    timeout(
        Duration::from_secs(20),
        BufReader::new(s).read_line(&mut reply),
    )
    .await??;
    println!("{}", reply.trim());
    ensure!(
        serde_json::from_str::<Value>(&reply)?["ok"] == true,
        "request rejected"
    );
    Ok(())
}
