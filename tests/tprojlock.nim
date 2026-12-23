## Unit tests for ide/projlock (single-instance project lock).

import std/[os, strutils, unittest]
import ide/projlock

let tmpRoot = getTempDir() / ("nimrad-tprojlock-" & $getCurrentProcessId())
let lockDir = tmpRoot / "locks"
let projA = tmpRoot / "projA" / "app.nimproj"
let projB = tmpRoot / "projB" / "app.nimproj"

removeDir(tmpRoot)
createDir(projA.parentDir)
createDir(projB.parentDir)

suite "project lock":
  test "acquire succeeds and writes owner pid":
    var a: ProjectLock
    check not isHeld(a)
    check lockOwnerPid(projA, lockDir) == 0
    check tryAcquire(projA, a, lockDir)
    check isHeld(a)
    check fileExists(lockFilePath(projA, lockDir))
    check lockOwnerPid(projA, lockDir) == getCurrentProcessId()
    # Project directory itself must never be polluted with .lock files.
    for kind, path in walkDir(projA.parentDir):
      check not path.endsWith(".lock")
    release(a)
    check not isHeld(a)

  test "second tryAcquire on same path returns false until released":
    var a, b: ProjectLock
    check tryAcquire(projA, a, lockDir)
    check not tryAcquire(projA, b, lockDir)
    check not isHeld(b)
    release(a)
    check tryAcquire(projA, b, lockDir)
    check isHeld(b)
    release(b)

  test "different project paths do not collide":
    var a, b: ProjectLock
    check tryAcquire(projA, a, lockDir)
    check tryAcquire(projB, b, lockDir)
    check isHeld(a)
    check isHeld(b)
    check lockFilePath(projA, lockDir) != lockFilePath(projB, lockDir)
    release(a)
    release(b)

  test "release is idempotent":
    var a: ProjectLock
    release(a) # releasing an unacquired lock is safe
    check tryAcquire(projA, a, lockDir)
    release(a)
    release(a)
    check not isHeld(a)

  test "canonical directory locking shares lock across trailing slash and symlink":
    let dirProj = tmpRoot / "folderProj"
    createDir(dirProj)
    let withSlash = dirProj & $DirSep
    check lockFilePath(dirProj, lockDir) == lockFilePath(withSlash, lockDir)
    var a, b: ProjectLock
    check tryAcquire(dirProj, a, lockDir)
    check not tryAcquire(withSlash, b, lockDir)
    check lockOwnerPid(withSlash, lockDir) == getCurrentProcessId()
    # Directory itself must never be polluted with .lock files.
    for kind, path in walkDir(dirProj):
      check not path.endsWith(".lock")
    when defined(posix):
      let linkPath = tmpRoot / "folderProjLink"
      createSymlink(dirProj, linkPath)
      check lockFilePath(dirProj, lockDir) == lockFilePath(linkPath, lockDir)
      check not tryAcquire(linkPath, b, lockDir)
    release(a)
    check tryAcquire(withSlash, b, lockDir)
    release(b)

  test "folder and .nimproj inside it have distinct locks":
    let dirProj = tmpRoot / "mixedProj"
    let manifestProj = dirProj / "app.nimproj"
    createDir(dirProj)
    writeFile(manifestProj, "{}")
    var dirLock, fileLock: ProjectLock
    check lockFilePath(dirProj, lockDir) != lockFilePath(manifestProj, lockDir)
    check tryAcquire(dirProj, dirLock, lockDir)
    check tryAcquire(manifestProj, fileLock, lockDir)
    check isHeld(dirLock)
    check isHeld(fileLock)
    release(dirLock)
    release(fileLock)

removeDir(tmpRoot)
