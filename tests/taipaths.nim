## Policy, TOCTOU-resistant read, `.aiignore` glob, and secret redaction tests.
when defined(posix) and not defined(nimradNoAi):
  import std/[assertions, os, strutils, tempfiles]
  when defined(posix):
    import std/posix
  import ide/aipaths

  when defined(posix):
    proc mkfifo(pathname: cstring, mode: Mode): cint {.
      importc: "mkfifo", header: "<sys/stat.h>".}

    proc openFdCount(): int =
      result = -1
      when defined(linux):
        var count = 0
        for _ in walkDir("/proc/self/fd", relative = true):
          inc count
        result = count

  proc writeSample(path, content: string) =
    createDir(parentDir(path))
    writeFile(path, content)

  proc newTempRoot(tag: string): string =
    result = createTempDir("nimrad_aipaths_" & tag, "")

  proc runTests() =
    let base = newTempRoot("suite")
    let proj = base / "proj"
    let proj2 = base / "proj2"
    let outside = base / "outside"
    let symRoot = base / "symproj"
    createDir(proj)
    createDir(proj2)
    createDir(outside)
    defer:
      if dirExists(base):
        removeDir(base)

    writeSample(proj / "src" / "main.nim", "echo \"hello\"\n")
    writeSample(proj / "src" / "secrets.nim", "proc hashPwd() = discard\n")
    writeSample(proj / "src" / "credentials.nim", "type Creds = object\n")
    writeSample(proj / "src" / "auth.nim", "proc check() = discard\n")
    writeSample(proj / "src" / "token.nim", "type Tok = object\n")
    writeSample(proj / "src" / "config.nim", "const Port = 8080\n")
    writeSample(proj / "lib" / "util.nim", "let answer = 42\n")
    writeSample(proj / "empty.txt", "")
    writeSample(proj2 / "sibling.nim", "echo 1\n")
    writeSample(outside / "secret.txt", "OUTSIDE_SECRET")

    when defined(posix):
      createSymlink(proj, symRoot)
      createSymlink(outside / "secret.txt", proj / "escape_file.txt")
      createSymlink(outside, proj / "escape_dir")
      createSymlink(proj / "src" / "main.nim", proj / "internal_link.nim")
      createHardlink(outside / "secret.txt", proj / "hardlink.txt")
      doAssert not allowedPath(proj, "hardlink.txt")
      doAssert readContextFile(proj, "hardlink.txt") == ""
      let fifoPath = proj / "pipe.fifo"
      doAssert mkfifo(fifoPath.cstring, Mode(0o600)) == 0

    block basic_allowed_and_unsaved:
      doAssert allowedPath(proj, "src/main.nim")
      doAssert allowedPath(proj, proj / "src" / "main.nim")
      doAssert allowedPath(proj, "./src/main.nim")
      doAssert allowedPath(proj, "src/unsaved_new.nim")
      doAssert allowedPath(proj, proj / "src" / "unsaved_new.nim")
      doAssert allowedPath(proj, "newdir/nested/unsaved.nim")
      doAssert allowedPath(proj, "src/../lib/util.nim")
      doAssert allowedPath(proj, "src/secrets.nim")
      doAssert allowedPath(proj, "src/credentials.nim")
      doAssert allowedPath(proj, "src/auth.nim")
      doAssert allowedPath(proj, "src/token.nim")
      doAssert allowedPath(proj, "src/config.nim")
      when defined(posix):
        doAssert allowedPath(symRoot, "src/main.nim")
        doAssert allowedPath(symRoot, symRoot / "src" / "main.nim")
        doAssert allowedPath(symRoot, proj / "src" / "main.nim")
        doAssert allowedPath(symRoot, "src/unsaved.nim")

    block denied_escapes_and_bad_paths:
      doAssert not allowedPath("", "src/main.nim")
      doAssert not allowedPath(proj, "")
      doAssert not allowedPath(proj, ".")
      doAssert not allowedPath(proj, proj)
      doAssert not allowedPath(proj, proj / ".")
      doAssert not allowedPath(proj, "../outside/secret.txt")
      doAssert not allowedPath(proj, "src/../../outside/secret.txt")
      doAssert not allowedPath(proj, "src/..")
      doAssert not allowedPath(proj, "newdir/../src/main.nim")
      doAssert not allowedPath(proj, outside / "secret.txt")
      doAssert not allowedPath(proj, proj2 / "sibling.nim")
      doAssert not allowedPath(proj, "src/main.nim\0.txt")
      doAssert not allowedPath(proj, "src\\..\\..\\outside\\secret.txt")
      doAssert not allowedPath(base / "does_not_exist", "src/main.nim")
      doAssert readContextFile(proj, "src/main.nim/") == ""
      doAssert readContextFile(proj, "src/.") == ""
      doAssert readContextFile(proj, "src/..") == ""
      doAssert readContextFile(proj, "src") == ""

    block sensitive_dirs_and_files:
      let denied = [
        ".git", ".git/config", ".git/HEAD", ".hg/hgrc", ".svn/entries",
        ".ssh/id_rsa", ".ssh/config", ".gnupg/pubring.kbx", ".aws/credentials",
        ".azure/profile", ".gcp/creds.json", ".kube/config", ".docker/config.json",
        ".terraform/terraform.tfstate", ".secrets/api.txt", ".env", ".env.local",
        ".ENV", "sub/.env.production", "prod.env", ".env.bak",
        "server.key", "server.key.old", "cert.pem", "bundle.p12", "app.pfx",
        "keys.jks", "vault.keystore", "pass.kdbx", "id_rsa", "id_ed25519",
        "id_ecdsa", "id_dsa", "id_rsa.bak", "id_ed25519.orig",
        "credentials.json", "secrets.yaml", "secret.toml", "app.secret.json",
        "db.secrets.yaml", "service-account.json", "client_secret.json",
        ".npmrc", ".pypirc", ".netrc", ".git-credentials", ".pgpass",
        ".htpasswd", "terraform.tfstate", "terraform.tfstate.backup",
        "terraform.tfvars", "master.key", "privkey.pem", "sub/.env"
      ]
      for p in denied:
        doAssert not allowedPath(proj, p), "expected denied: " & p
        doAssert readContextFile(proj, p) == "", "expected empty read: " & p

    block symlinks_and_special_files:
      when defined(posix):
        doAssert not allowedPath(proj, "escape_file.txt")
        doAssert readContextFile(proj, "escape_file.txt") == ""
        doAssert not allowedPath(proj, "escape_dir")
        doAssert not allowedPath(proj, "escape_dir/secret.txt")
        doAssert not allowedPath(proj, "escape_dir/unsaved.txt")
        doAssert not allowedPath(proj, "escape_dir/../src/main.nim")
        doAssert readContextFile(proj, "escape_dir/secret.txt") == ""
        doAssert not allowedPath(proj, "internal_link.nim")
        doAssert readContextFile(proj, "internal_link.nim") == ""
        doAssert not allowedPath(proj, "pipe.fifo")
        doAssert readContextFile(proj, "pipe.fifo") == ""

    block read_content_and_bounds:
      doAssert readContextFile(proj, "src/main.nim") == "echo \"hello\"\n"
      doAssert readContextFile(proj, proj / "lib" / "util.nim") == "let answer = 42\n"
      doAssert readContextFile(proj, "empty.txt") == ""
      doAssert readContextFile(proj, "src/missing.nim") == ""
      let bigContent = "A".repeat(MaxContextBytes + 5000)
      writeSample(proj / "big.txt", bigContent)
      let bigRead = readContextFile(proj, "big.txt")
      doAssert bigRead.len == MaxContextBytes
      doAssert bigRead == "A".repeat(MaxContextBytes)

    block aiignore_globs:
      let igProj = newTempRoot("ignore")
      defer:
        if dirExists(igProj): removeDir(igProj)
      writeSample(igProj / ".aiignore",
        "# comment\r\n" &
        "*.log\r\n" &
        "!important.log\r\n" &
        "!.env\r\n" &
        "build/\r\n" &
        "!build/keep.txt\r\n" &
        "/rootonly.txt\r\n" &
        "config/*.ini\r\n" &
        "**/generated/**\r\n" &
        "temp?.txt\r\n" &
        "[ab].txt\r\n" &
        "[!0-9].dat\r\n" &
        "lit\\*star.txt\r\n")
      writeSample(igProj / "app.log", "x")
      writeSample(igProj / "important.log", "keep")
      writeSample(igProj / ".env", "TOP=SECRET")
      writeSample(igProj / "build" / "keep.txt", "no")
      writeSample(igProj / "rootonly.txt", "no")
      writeSample(igProj / "sub" / "rootonly.txt", "yes")
      writeSample(igProj / "sub" / "debug.log", "no")
      writeSample(igProj / "config" / "a.ini", "no")
      writeSample(igProj / "sub" / "config" / "a.ini", "yes")
      writeSample(igProj / "src" / "generated" / "gen.nim", "no")
      writeSample(igProj / "temp1.txt", "no")
      writeSample(igProj / "temp12.txt", "yes")
      writeSample(igProj / "a.txt", "no")
      writeSample(igProj / "c.txt", "yes")
      writeSample(igProj / "x.dat", "no")
      writeSample(igProj / "1.dat", "yes")
      writeSample(igProj / "lit*star.txt", "no")
      writeSample(igProj / "litXXstar.txt", "yes")
      writeSample(igProj / "nested" / ".aiignore", "*.local\n")
      writeSample(igProj / "nested" / "x.local", "no")
      writeSample(igProj / "other" / "x.local", "yes")

      doAssert not allowedPath(igProj, "app.log")
      doAssert not allowedPath(igProj, "unsaved.log")
      doAssert not allowedPath(igProj, "sub/debug.log")
      doAssert allowedPath(igProj, "important.log")
      doAssert readContextFile(igProj, "important.log") == "keep"
      doAssert not allowedPath(igProj, ".env")
      doAssert readContextFile(igProj, ".env") == ""
      doAssert not allowedPath(igProj, "build")
      doAssert not allowedPath(igProj, "build/keep.txt")
      doAssert not allowedPath(igProj, "build/new.txt")
      doAssert not allowedPath(igProj, "rootonly.txt")
      doAssert allowedPath(igProj, "sub/rootonly.txt")
      doAssert not allowedPath(igProj, "config/a.ini")
      doAssert allowedPath(igProj, "sub/config/a.ini")
      doAssert not allowedPath(igProj, "src/generated/gen.nim")
      doAssert not allowedPath(igProj, "temp1.txt")
      doAssert allowedPath(igProj, "temp12.txt")
      doAssert not allowedPath(igProj, "a.txt")
      doAssert allowedPath(igProj, "c.txt")
      doAssert not allowedPath(igProj, "x.dat")
      doAssert allowedPath(igProj, "1.dat")
      doAssert not allowedPath(igProj, "lit*star.txt")
      doAssert allowedPath(igProj, "litXXstar.txt")
      doAssert not allowedPath(igProj, "nested/x.local")
      doAssert allowedPath(igProj, "nested/../other/x.local")
      doAssert allowedPath(igProj, "other/x.local")

      # Regular file named after a dir-only rule is allowed.
      writeSample(igProj / "dirfile", "ok")
      writeFile(igProj / ".aiignore", "dirfile/\n")
      doAssert allowedPath(igProj, "dirfile")
      doAssert readContextFile(igProj, "dirfile") == "ok"

    block aiignore_fail_closed:
      let badPatterns = [
        "[[:alpha:]].nim",
        "[unclosed\n",
        "[z-a]\n",
        "trailing\\\n",
        "!\n",
        "bad\0pat\n",
        "a".repeat(MaxContextBytes + 10)
      ]
      for idx, pat in badPatterns:
        let r = newTempRoot("badig_" & $idx)
        defer:
          if dirExists(r): removeDir(r)
        writeSample(r / "ok.nim", "echo 1\n")
        writeSample(r / ".aiignore", pat)
        doAssert not allowedPath(r, "ok.nim"), "expected fail-closed for case " & $idx
        doAssert readContextFile(r, "ok.nim") == ""

      when defined(posix):
        let symIg = newTempRoot("symig")
        defer:
          if dirExists(symIg): removeDir(symIg)
        writeSample(symIg / "ok.nim", "echo 1\n")
        writeSample(symIg / "real_ignore", "*.log\n")
        createSymlink(symIg / "real_ignore", symIg / ".aiignore")
        doAssert not allowedPath(symIg, "ok.nim")
        doAssert readContextFile(symIg, "ok.nim") == ""

        let fifoIg = newTempRoot("fifoig")
        defer:
          if dirExists(fifoIg): removeDir(fifoIg)
        writeSample(fifoIg / "ok.nim", "echo 1\n")
        doAssert mkfifo((fifoIg / ".aiignore").cstring, Mode(0o600)) == 0
        doAssert not allowedPath(fifoIg, "ok.nim")
        doAssert readContextFile(fifoIg, "ok.nim") == ""

        if geteuid() != 0:
          let unreadableIg = newTempRoot("unreadableig")
          defer:
            if dirExists(unreadableIg):
              setFilePermissions(unreadableIg / ".aiignore", {fpUserRead, fpUserWrite})
              removeDir(unreadableIg)
          writeSample(unreadableIg / "ok.nim", "echo 1\n")
          writeSample(unreadableIg / ".aiignore", "*.log\n")
          setFilePermissions(unreadableIg / ".aiignore", {})
          doAssert not allowedPath(unreadableIg, "ok.nim")
          doAssert readContextFile(unreadableIg, "ok.nim") == ""

    block fd_leak_check:
      when defined(linux):
        let before = openFdCount()
        for _ in 0..<50:
          doAssert allowedPath(proj, "src/main.nim")
          doAssert readContextFile(proj, "src/main.nim").len > 0
          doAssert not allowedPath(proj, ".env")
          doAssert readContextFile(proj, "escape_file.txt") == ""
        let after = openFdCount()
        doAssert after == before, "fd leak detected: " & $before & " -> " & $after

    writeFile(proj / ".aiignore", "\xEF\xBB\xBFsrc/\n")
    doAssert not allowedPath(proj, "src/main.nim")
    writeFile(proj / "big.txt", repeat('a', MaxContextBytes - 1) & "€")
    doAssert readContextFile(proj, "big.txt").len == MaxContextBytes - 1
    for decl in ["const apiKey* = \"hidden\"", "let password: string = \"hidden\"",
                 "let password = \"\"\"hidden\"\"\""]:
      doAssert "hidden" notin redactContext(decl), decl
    block redact_secrets:
      doAssert redactContext("") == ""

      let pem = "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n" &
        "-----END RSA PRIVATE KEY-----\nafter"
      doAssert redactContext(pem) == "before\n[REDACTED PRIVATE KEY]\n\n\nafter"

      let truncPem = "k=\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAb3BlbnNzaC..."
      doAssert redactContext(truncPem) == "k=\n[REDACTED PRIVATE KEY]"

      let url = "DATABASE_URL=postgres://admin:s3cr3tP4ss@db.local:5432/app"
      doAssert redactContext(url) == "DATABASE_URL=postgres://admin:[REDACTED]@db.local:5432/app"
      doAssert redactContext("https://example.com/docs") == "https://example.com/docs"
      # The last "@" ends the user information, so a password may hold one.
      doAssert redactContext("https://admin:p@ss@db.local/app") ==
        "https://admin:[REDACTED]@db.local/app"
      # Nim raw and prefixed literals are values too, not short identifiers.
      for literal in ["r\"hunter2\"", "fmt\"hunter2\"", "r\"\"\"hunter2\"\"\""]:
        for decl in ["let password = ", "const apiKey*: string = "]:
          let masked = redactContext(decl & literal)
          doAssert "hunter2" notin masked, masked
          doAssert redactContext(masked) == masked, masked
      doAssert redactContext("let password = r\"hun\"\"ter2\"") == "let password = r\"[REDACTED]\""

      let authH = "Authorization: Bearer abcdef1234567890"
      doAssert redactContext(authH) == "Authorization: Bearer [REDACTED]"
      let basicH = "Authorization: Basic dXNlcjpwYXNz"
      doAssert redactContext(basicH) == "Authorization: Basic [REDACTED]"

      let envLines = "DB_PASSWORD=hunter2\napi_key: supersecretvalue\n" &
        "{\"client_secret\": \"a\\\"bsecret\", \"name\": \"demo\"}"
      let redEnv = redactContext(envLines)
      doAssert "hunter2" notin redEnv
      doAssert "supersecretvalue" notin redEnv
      doAssert "bsecret" notin redEnv
      doAssert "\"name\": \"demo\"" in redEnv

      # Soft token/pass keys, userinfo-only URLs, and escaped JSON inside Nim strings
      doAssert "disc123" notin redactContext("DISCORD_TOKEN=disc123")
      doAssert "bot999" notin redactContext("BOT_TOKEN = \"bot999\"")
      doAssert "tg777" notin redactContext("const telegramToken = \"tg777\"")
      doAssert "dbsecret" notin redactContext("DB_PASS=dbsecret")
      doAssert redactContext("https://tok1234567890@github.com/org/repo") ==
        "https://[REDACTED]@github.com/org/repo"
      doAssert redactContext("ssh://git@github.com/org/repo") ==
        "ssh://git@github.com/org/repo"
      let escJson = "let body = \"{\\\"password\\\": \\\"escsecret\\\", \\\"user\\\": \\\"alice\\\"}\""
      let redEsc = redactContext(escJson)
      doAssert "escsecret" notin redEsc, redEsc
      doAssert "alice" in redEsc, redEsc
      doAssert redactContext(redEsc) == redEsc, redEsc

      let prefixes = [
        "sk-proj-1234567890abcdefghijklmnop",
        "sk-ant-1234567890abcdefghijklmnop",
        "sk-1234567890abcdefghijklmnop",
        "AKIAIOSFODNN7EXAMPLE",
        "ghp_1234567890abcdefghij123456",
        "github_pat_1234567890abcdefghij123456",
        "glpat-1234567890abcdef",
        "AIzaSyA1234567890abcdefghijklmnopqrstuvwx",
        "xoxb-123456789012-1234567890123",
        "sk_live_1234567890abcdef1234",
        "hf_1234567890abcdefghij1234",
        "npm_1234567890abcdefghij1234",
        "pypi-1234567890abcdefghij1234",
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N"
      ]
      for secret in prefixes:
        let outText = redactContext("val " & secret & " end")
        doAssert outText == "val [REDACTED] end", "not redacted: " & secret & " -> " & outText

      let benign = "proc login(username, password: string): bool =\n" &
        "  let password = getPassword()\n" &
        "  let nextToken = lexer.next\n" &
        "  let maxTokens = 1024\n" &
        "  let secretCount = 0\n" &
        "  if password == \"\": return false\n" &
        "  echo \"hello world\"\n"
      doAssert redactContext(benign) == benign

      let mixed = pem & "\n" & url & "\n" & authH & "\n" & envLines & "\n" & prefixes[0]
      let once = redactContext(mixed)
      doAssert redactContext(once) == once

  runTests()
