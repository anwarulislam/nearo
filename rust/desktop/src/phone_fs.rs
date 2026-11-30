//! File access to the storage a paired phone shares. Both transports use the
//! same photo index, file listing and Finder filesystem.
use crate::adb::{Adb, AdbFile};
use ssh2::{FileStat, OpenFlags, OpenType, Sftp};
use std::{
    io::{self, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
};

pub enum PhoneFs {
    Sftp(Sftp),
    Adb(Adb),
}
impl PhoneFs {
    pub fn realpath(&self, path: &Path) -> io::Result<PathBuf> {
        match self {
            Self::Sftp(fs) => Ok(fs.realpath(path)?),
            Self::Adb(fs) => fs.realpath(path),
        }
    }
    pub fn readdir(&self, path: &Path) -> io::Result<Vec<(PathBuf, FileStat)>> {
        match self {
            Self::Sftp(fs) => Ok(fs.readdir(path)?),
            Self::Adb(fs) => fs.readdir(path),
        }
    }
    pub fn open(&self, path: &Path) -> io::Result<PhoneFile> {
        self.open_mode(path, OpenFlags::READ)
    }
    pub fn open_mode(&self, path: &Path, flags: OpenFlags) -> io::Result<PhoneFile> {
        match self {
            Self::Sftp(fs) => Ok(PhoneFile::Sftp(fs.open_mode(
                path,
                flags,
                0o600,
                OpenType::File,
            )?)),
            Self::Adb(fs) => Ok(PhoneFile::Adb(Box::new(fs.file(path, flags)?))),
        }
    }
    #[cfg(target_os = "macos")]
    pub fn stat(&self, path: &Path) -> io::Result<FileStat> {
        match self {
            Self::Sftp(fs) => Ok(fs.lstat(path)?),
            Self::Adb(fs) => fs.stat(path),
        }
    }
    #[cfg(target_os = "macos")]
    pub fn mkdir(&self, path: &Path) -> io::Result<()> {
        match self {
            Self::Sftp(fs) => Ok(fs.mkdir(path, 0o700)?),
            Self::Adb(fs) => fs.change("mkdir", path, None),
        }
    }
    #[cfg(target_os = "macos")]
    pub fn remove(&self, path: &Path, directory: bool) -> io::Result<()> {
        match self {
            Self::Sftp(fs) => if directory {
                fs.rmdir(path)
            } else {
                fs.unlink(path)
            }
            .map_err(Into::into),
            Self::Adb(fs) => fs.change(if directory { "rmdir" } else { "rm" }, path, None),
        }
    }
    #[cfg(target_os = "macos")]
    pub fn rename(&self, src: &Path, dest: &Path) -> io::Result<()> {
        match self {
            Self::Sftp(fs) => Ok(fs.rename(src, dest, None)?),
            Self::Adb(fs) => fs.change("mv", src, Some(dest)),
        }
    }
}
pub enum PhoneFile {
    Sftp(ssh2::File),
    Adb(Box<AdbFile>),
}
impl PhoneFile {
    pub fn stat(&mut self) -> io::Result<FileStat> {
        match self {
            Self::Sftp(f) => Ok(f.stat()?),
            Self::Adb(f) => f.stat(),
        }
    }
}
impl Read for PhoneFile {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Sftp(f) => f.read(buf),
            Self::Adb(f) => f.local.read(buf),
        }
    }
}
impl Seek for PhoneFile {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        match self {
            Self::Sftp(f) => f.seek(pos),
            Self::Adb(f) => f.local.seek(pos),
        }
    }
}
impl Write for PhoneFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Self::Sftp(f) => f.write(buf),
            Self::Adb(f) => f.write(buf),
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Sftp(f) => f.flush(),
            Self::Adb(f) => f.flush(),
        }
    }
}
