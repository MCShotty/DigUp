//! The folders code search offers before the person picks their own (the Mac app's CodeFolders.swift): where people
//! keep repositories.

use std::path::{Path, PathBuf};

/// Home folders that aren't where code is kept (Windows', Linux's and the Mac's).
const NOT_CODE: [&str; 20] = ["Desktop", "Documents", "Downloads", "Pictures", "Videos", "Music", "Movies", "Public",
                              "Templates", "Library", "Applications", "AppData", "OneDrive", "Contacts", "Favorites",
                              "Links", "Saved Games", "Searches", "3D Objects", "snap"];
/// The names people keep repositories under in Documents and on the Desktop.
const HOLDERS: [&str; 8] = ["GitHub", "Code", "Projects", "Developer", "dev", "src", "repos", "Repositories"];

/// Returns true if a top-level home directory should never be scanned for repositories (hidden folders,
/// system/user-data folders case-insensitively, and OneDrive / OneDrive - <Org> cloud folders).
fn is_excluded_home_dir(name: &str) -> bool {
    if name.starts_with('.') {
        return true;
    }
    if NOT_CODE.iter().any(|skip| skip.eq_ignore_ascii_case(name)) {
        return true;
    }
    let lower = name.to_ascii_lowercase();
    lower == "onedrive" || lower.starts_with("onedrive ") || lower.starts_with("onedrive-")
}

/// The home folder's folders that hold a repository (themselves or one level down), the usual places for them in
/// Documents and on the Desktop, and Visual Studio's source\repos; by name.
pub fn candidates(home: &Path) -> Vec<PathBuf> {
    let mut found: Vec<PathBuf> = std::fs::read_dir(home)
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .filter(|entry| {
            let name = entry.file_name().to_string_lossy().to_string();
            !is_excluded_home_dir(&name)
        })
        .map(|entry| entry.path())
        .filter(|folder| folder.is_dir() && holds_code(folder))
        .collect();
    for parent in ["Documents", "Desktop"] {
        let base = home.join(parent);
        if base.is_dir() {
            found.extend(
                HOLDERS
                    .iter()
                    .map(|name| base.join(name))
                    .filter(|folder| folder.is_dir() && holds_code(folder)),
            );
        }
    }
    let has_source = found.iter().any(|folder| {
        folder.parent() == Some(home)
            && folder.file_name().is_some_and(|name| name.to_string_lossy().eq_ignore_ascii_case("source"))
    });
    let repos = home.join("source").join("repos");
    if !has_source && repos.is_dir() && holds_code(&repos) {
        found.push(repos);
    }
    found.sort_by(|a, b| {
        let name_a = a.file_name().map(|n| n.to_string_lossy().to_lowercase());
        let name_b = b.file_name().map(|n| n.to_string_lossy().to_lowercase());
        name_a.cmp(&name_b).then_with(|| a.to_string_lossy().to_lowercase().cmp(&b.to_string_lossy().to_lowercase()))
    });
    if cfg!(windows) {
        found.dedup_by(|a, b| a.to_string_lossy().eq_ignore_ascii_case(&b.to_string_lossy()));
    } else {
        found.dedup();
    }
    found
}

/// A repository, or a folder with one in it (one level down; the first 500 folders looked at).
fn holds_code(folder: &Path) -> bool {
    if folder.join(".git").exists() {
        return true;
    }
    std::fs::read_dir(folder)
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .filter(|entry| {
            !entry.file_name().to_string_lossy().starts_with('.')
                && entry
                    .file_type()
                    .is_ok_and(|ft| ft.is_dir() || (ft.is_symlink() && entry.path().is_dir()))
        })
        .take(500)
        .any(|entry| entry.path().join(".git").exists())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offers_folders_that_hold_repositories() {
        let home = std::env::temp_dir().join(format!("digup-code-home-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        for repo in ["Codes/app/.git", "tool/.git", "Documents/GitHub/site/.git", "Documents/notes/x/.git",
                     "Downloads/thing/.git", "source/repos/game/.git", ".hidden/repo/.git", "papers/drafts"] {
            std::fs::create_dir_all(home.join(repo)).unwrap();
        }
        let found = candidates(&home);
        assert_eq!(found, [home.join("Codes"), home.join("Documents/GitHub"), home.join("source/repos"), home.join("tool")]);
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn excludes_case_insensitive_and_onedrive_business_folders() {
        assert!(is_excluded_home_dir("Downloads"));
        assert!(is_excluded_home_dir("downloads"));
        assert!(is_excluded_home_dir("ONEDRIVE"));
        assert!(is_excluded_home_dir("OneDrive - Contoso"));
        assert!(is_excluded_home_dir("onedrive-personal"));
        assert!(is_excluded_home_dir(".config"));
        assert!(!is_excluded_home_dir("onedriver"));
        assert!(!is_excluded_home_dir("Projects"));

        let home = std::env::temp_dir().join(format!("digup-code-onedrive-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        for repo in ["OneDrive - Acme Corp/repo/.git", "downloads/cloned/.git", "work/app/.git"] {
            std::fs::create_dir_all(home.join(repo)).unwrap();
        }
        // Regular files inside a candidate folder must not exhaust the directory probe limit.
        std::fs::write(home.join("work/README.md"), "hi").unwrap();
        let found = candidates(&home);
        assert_eq!(found, [home.join("work")]);
        std::fs::remove_dir_all(home).unwrap();
    }
}
