// Per-user files live in the locked, private state directory of tunscaled.
use super::*;
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use zeroize::Zeroizing;

const DIR: &str = "profiles";
fn valid(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}
fn path(id: &str) -> Result<PathBuf> {
    ensure!(valid(id), "Invalid profile name");
    Ok(Path::new(DIR).join(format!("{id}.ovpn")))
}

fn persist(file: &Path, data: &str) -> Result<()> {
    let tmp = file.with_extension("tmp");
    if tmp.try_exists()? {
        fs::remove_file(&tmp)?;
    }
    let mut out = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = (|| {
        out.write_all(data.as_bytes())?;
        out.sync_all()?;
        fs::rename(&tmp, file)
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result.context("Cannot save OpenVPN profile")
}

pub fn init(mode: Mode) -> Result<()> {
    fs::create_dir_all(DIR)?;
    let info = fs::symlink_metadata(DIR)?;
    ensure!(
        info.is_dir() && info.uid() == unsafe { libc::geteuid() } && info.mode() & 0o077 == 0,
        "Invalid profile directory"
    );
    if let Mode::Service(uid, _) = mode {
        let marker = Path::new("profiles/.imported");
        if !marker.try_exists()? {
            let from = Path::new("/Library/Application Support/Tunscale/openvpn");
            if from.try_exists()? {
                let user = std::process::Command::new("/usr/bin/id")
                    .args(["-un", &uid.to_string()])
                    .output()?;
                ensure!(user.status.success(), "Unknown account");
                migrate(
                    from,
                    Path::new(DIR),
                    String::from_utf8(user.stdout)?.trim(),
                    0,
                )?;
            }
            fs::File::create_new(marker)?;
        }
    }
    Ok(())
}

fn migrate(from: &Path, to: &Path, user: &str, owner: u32) -> Result<()> {
    let dir = fs::symlink_metadata(from)?;
    ensure!(
        dir.is_dir() && dir.uid() == owner && dir.mode() & 0o022 == 0,
        "Unsafe source directory"
    );
    let suffix = format!("management-client-user {user}");
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let name = entry.file_name();
        if !name
            .to_str()
            .and_then(|n| n.strip_suffix(".ovpn"))
            .is_some_and(valid)
        {
            continue;
        }
        let dest = to.join(name);
        let info = fs::symlink_metadata(entry.path())?;
        if dest.try_exists()? || !info.is_file() || info.uid() != owner || info.mode() & 0o077 != 0
        {
            continue;
        }
        let data = Zeroizing::new(fs::read_to_string(entry.path())?);
        if let Some((config, tag)) = data.trim_end().rsplit_once('\n')
            && tag == suffix
        {
            persist(&dest, config)?;
        }
    }
    Ok(())
}

#[derive(serde::Serialize)]
pub struct Servers {
    pub count: usize,
    random: bool,
}

// Only inspect normalized top-level options, never inline material.
fn servers(config: &str) -> Servers {
    let mut result = Servers {
        count: 0,
        random: false,
    };
    let mut block = false;
    for line in config.lines() {
        if line.starts_with('<') {
            block = !line.starts_with("</");
        } else if !block {
            let mut fields = line.split_whitespace();
            match fields.next() {
                Some("remote") => result.count += 1,
                Some("remote-random") if fields.next().is_none() => result.random = true,
                _ => {}
            }
        }
    }
    result
}

#[derive(Default)]
pub struct Catalog {
    pub ids: Vec<String>,
    pub servers: std::collections::BTreeMap<String, Servers>,
}
pub fn list() -> Result<Catalog> {
    let mut ids = Vec::new();
    for entry in fs::read_dir(DIR)? {
        let entry = entry?;
        if entry.file_type()?.is_file()
            && let Some(id) = entry
                .file_name()
                .to_str()
                .and_then(|n| n.strip_suffix(".ovpn"))
            && valid(id)
        {
            ids.push(id.to_owned());
        }
    }
    ids.sort();
    let servers = ids
        .iter()
        .filter_map(|id| {
            let config = read(id).ok()?;
            Some((id.clone(), servers(&config)))
        })
        .collect();
    Ok(Catalog { ids, servers })
}

pub fn read(id: &str) -> Result<Zeroizing<String>> {
    let file = path(id)?;
    let info = fs::symlink_metadata(&file).context("Profile not installed")?;
    ensure!(
        info.is_file() && info.uid() == unsafe { libc::geteuid() } && info.mode() & 0o077 == 0,
        "Unsafe profile file"
    );
    Ok(Zeroizing::new(fs::read_to_string(file)?))
}

pub fn save(id: &str, config: &str, replace: bool) -> Result<()> {
    let file = path(id)?;
    ensure!(
        file.try_exists()? == replace,
        "Profile list changed. Check the profile name."
    );
    ensure!(config.len() <= 1 << 20, "Profile too large");
    installed::parse(config)?;
    persist(&file, config)
}
pub fn remove(id: &str) -> Result<()> {
    fs::remove_file(path(id)?).context("Cannot remove OpenVPN profile")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn server_options_ignore_inline_material() {
        let s =
            servers("remote one\n<ca>\nremote hidden\nremote-random\n</ca>\nremote two 1194 udp\n");
        assert_eq!(s.count, 2);
        assert!(!s.random);
        assert!(servers("remote-random\nremote x").random);
    }
    #[test]
    fn imports_only_private_matching_profiles_without_overwriting() {
        let root = std::env::temp_dir().join(format!("tunscale-import-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let to = root.join("dest");
        fs::create_dir(&to).unwrap();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        for (id, name) in [("demo", "alice"), ("other", "bob"), ("public", "alice")] {
            persist(
                &root.join(format!("{id}.ovpn")),
                &format!("client\nmanagement-client-user {name}\n"),
            )
            .unwrap();
        }
        fs::set_permissions(root.join("public.ovpn"), fs::Permissions::from_mode(0o644)).unwrap();
        let run = || migrate(&root, &to, "alice", unsafe { libc::geteuid() }).unwrap();
        run();
        assert_eq!(fs::read_dir(&to).unwrap().count(), 1);
        assert_eq!(fs::read_to_string(to.join("demo.ovpn")).unwrap(), "client");
        persist(&to.join("demo.ovpn"), "updated").unwrap();
        run();
        assert_eq!(fs::read_to_string(to.join("demo.ovpn")).unwrap(), "updated");
        assert!(root.join("demo.ovpn").exists());
        fs::remove_dir_all(root).unwrap();
    }
}
