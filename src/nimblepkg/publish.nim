# Copyright (C) Andreas Rumpf. All rights reserved.
# BSD License. Look at license.txt for more info.

## Implements 'nimble publish' to create a pull request against
## nim-lang/packages automatically.

import system except TResult
import strutils, json, os, browsers, times, uri
import common, tools, cli, config, options, packageinfotypes, sha1hashes, version, download
import strformat, sequtils, sets, random, streams
import chronos/apps/http/httpclient
{.warning[UnusedImport]: off.}

type
  Auth = object
    user: string
    token: string  ## GitHub access token
    session: HttpSessionRef ## http session for doing API requests
    headers: seq[HttpHeaderTuple]

const
  ApiKeyFile = "github_api_token"
  ApiTokenEnvironmentVariable = "NIMBLE_GITHUB_API_TOKEN"
  ReposUrl = "https://api.github.com/repos/"
  defaultBranch = "master" # Default branch on https://github.com/nim-lang/packages
  PushTokenVar = "NIMBLE_PUBLISH_TOKEN"
  # Answers git's request for a password with the token in `PushTokenVar`.
  PushTokenHelper = "!f() { test \"$1\" = get && echo \"password=$" &
                    PushTokenVar & "\"; }; f"

proc saveToken*(path, token: string) =
  ## Writes `token` to `path`, readable and writable by the user only.
  writeFile(path, "")
  setFilePermissions(path, {fpUserRead, fpUserWrite})
  writeFile(path, token)

proc loadToken*(path: string): string =
  ## Reads the token in `path`. The file is made the user's only, as
  ## `saveToken` writes it.
  result = readFile(path).strip()
  when defined(posix):
    let perms = getFilePermissions(path)
    let userPerms = perms * {fpUserRead, fpUserWrite, fpUserExec}
    if perms != userPerms:
      try:
        setFilePermissions(path, userPerms)
      except OSError:
        display("Warning:", "Could not change the permissions of " & path &
                " to the user's only.", Warning, HighPriority)

proc gitWithPushToken*(args: string): string =
  ## A git command that gets its password from the token in `PushTokenVar`
  ## (see `withPushToken`). The empty `credential.helper` drops the helpers
  ## the user has set up, so the one after it is the only one asked.
  "git -c credential.helper= -c " &
    quoteShell("credential.helper=" & PushTokenHelper) & " " & args

template withPushToken*(token: string, body: untyped) =
  ## Runs `body` with `token` available to `gitWithPushToken` commands.
  putEnv(PushTokenVar, token)
  try:
    body
  finally:
    delEnv(PushTokenVar)

proc pushCmd*(user, branch: string): string =
  ## Pushes `branch` to `user`'s fork of the packages repository.
  gitWithPushToken("push " &
    quoteShell("https://" & user & "@github.com/" & user & "/packages") & " " &
    quoteShell(branch))

proc userAborted() =
  raise nimbleError("User aborted the process.")

proc createHeaders(a: var Auth) =
  a.headers = @{
    UserAgentHeader: nimbleUserAgent,
    "Authorization": "token $1" % a.token,
    "Content-Type": "application/x-www-form-urlencoded",
    "Accept": "*/*"
  }

proc requestNewToken(cfg: Config): string =
  display("Info:", "Please create a new personal access token on GitHub in" &
          " order to allow Nimble to fork the packages repository.",
          priority = HighPriority)
  display("Hint:", "Make sure to give the access token access to public repos and workflows" &
          " (public_repo and workflow scopes)!", Warning, HighPriority)
  sleep(5000)
  display("Info:", "Your default browser should open with the following URL: " &
          "https://github.com/settings/tokens/new", priority = HighPriority)
  sleep(3000)
  openDefaultBrowser("https://github.com/settings/tokens/new")
  let token = promptCustom("Personal access token?", "").strip()
  # inform the user that their token will be written to disk
  let tokenWritePath = cfg.nimbleDir / ApiKeyFile
  display("Info:", "Writing access token to file:" & tokenWritePath,
          priority = HighPriority)
  saveToken(tokenWritePath, token)
  sleep(3000)
  return token

proc getGithubAuth(o: Options): Auth =
  let
    cfg = o.config
    flags =
      if o.disableSslCertCheck:
        {HttpClientFlag.NoVerifyHost, HttpClientFlag.NoVerifyServerName}
      else:
        {}

  result.session = HttpSessionRef.new(
    flags = flags, provider = getProvider($o.config.httpProxy)
  )

  # always prefer the environment variable to asking for a new one
  if existsEnv(ApiTokenEnvironmentVariable):
    result.token = getEnv(ApiTokenEnvironmentVariable)
    display("Info:", "Using the '" & ApiTokenEnvironmentVariable &
            "' environment variable for the GitHub API Token.",
            priority = HighPriority)
  else:
    # try to read from disk, if it cannot be found write a new one
    try:
      let apiTokenFilePath = cfg.nimbleDir / ApiKeyFile
      result.token = loadToken(apiTokenFilePath)
      display("Info:", "Using GitHub API Token in file: " & apiTokenFilePath,
              priority = HighPriority)
    except IOError:
      result.token = requestNewToken(cfg)
  createHeaders(result)
  let
    req = HttpClientRequestRef.new(
      result.session, "https://api.github.com/user",
      maxResponseHeadersSize = nimbleMaxResponseHeadersSize, headers = result.headers
    ).valueOr:
      raise newException(HttpRequestError, error)
    resp = waitFor req.send()
    respData = parseJson(bytesToString(waitFor resp.getBodyBytes()))

  result.user = respData["login"].str
  display("Success:", "Verified as " & result.user, DisplayType.Success, HighPriority)

proc isCorrectFork(j: JsonNode): bool =
  # Check whether this is a fork of the nimble packages repo.
  result = false
  if j{"fork"}.getBool():
    result = j{"parent"}{"full_name"}.getStr() == "nim-lang/packages"

proc forkExists(a: Auth): bool =
  try:
    let req = HttpClientRequestRef.new(
      a.session, ReposUrl & a.user & "/packages",
      maxResponseHeadersSize = nimbleMaxResponseHeadersSize, headers = a.headers
    ).valueOr:
        raise nimbleError("Unable to create fork request: " & $error)
    let resp = waitFor req.send()
    let data = bytesToString(waitFor resp.getBodyBytes())
    let j = parseJson(data)
    result = isCorrectFork(j)
    waitFor resp.closeWait()
  except JsonParsingError, HttpError:
    result = false

proc createFork(a: Auth) =
  try:
    let req = HttpClientRequestRef.new(
      a.session, ReposUrl & "nim-lang/packages/forks", MethodPost,
      maxResponseHeadersSize = nimbleMaxResponseHeadersSize, headers = a.headers
    ).valueOr:
        raise nimbleError("Unable to create fork request: " & $error)
    let resp = waitFor req.send()
    if resp.status >= 400:
      waitFor resp.closeWait()
      raise newException(HttpRequestError,
                         "Server returned status: " & $resp.status)
    waitFor resp.closeWait()
  except HttpError:
    raise nimbleError("Unable to create fork. Access token" &
                       " might not have enough permissions.")

proc createPullRequest(a: Auth, pkg: PackageInfo, url, branch: string): string =
  display("Info", "Creating PR", priority = HighPriority)
  let payload = %* {
      "title": &"Add package {pkg.basicInfo.name}",
      "head": &"{a.user}:{branch}",
      "base": defaultBranch,
      "body": &"{pkg.description}\n\n{url}"
  }
  let req = HttpClientRequestRef.new(
      a.session,
      ReposUrl & "nim-lang/packages/pulls",
      MethodPost,
      maxResponseHeadersSize = nimbleMaxResponseHeadersSize,
      headers = a.headers,
      body = stringToBytes($payload)
    ).valueOr:
      raise nimbleError("Unable to create PR request: " & $error)
  let resp = waitFor req.send()
  let body = bytesToString(waitFor resp.getBodyBytes())
  var pr = parseJson(body)
  waitFor resp.closeWait()
  return pr{"html_url"}.getStr()

proc `%`(s: openArray[string]): JsonNode =
  result = newJArray()
  for x in s: result.add(%x)

proc packageStarts(packages: string): seq[int] =
  ## The offsets of the `{` that open the packages of the JSON array
  ## `packages`, which must be valid JSON.
  var depth = 0
  var i = 0
  while i < packages.len:
    case packages[i]
    of '"':
      inc i
      while packages[i] != '"':
        if packages[i] == '\\': inc i
        inc i
    of '{':
      if depth == 1: result.add i
      inc depth
    of '[': inc depth
    of '}', ']': dec depth
    else: discard
    inc i

proc addPackage*(packages: string; entry: JsonNode; r: var Rand): string =
  ## Puts `entry` before a random package of the JSON array `packages`,
  ## never at the end: packages waiting to be merged that were all added at
  ## the same place conflict with each other. The rest of `packages` stays
  ## as it is, so the change is only the new entry.
  let parsed = parseJson(newStringStream(packages), "packages.json")
  if parsed.kind != JArray:
    raise nimbleError("packages.json is not a list of packages.")
  if parsed.len == 0:
    return pretty(%[entry]) & "\n"
  let starts = packageStarts(packages)
  doAssert starts.len == parsed.len
  let at = starts[r.rand(starts.len - 1)]
  var lineStart = at
  while lineStart > 0 and packages[lineStart - 1] notin {'\n', '\r'}:
    dec lineStart
  var indent = ""
  for c in packages.toOpenArray(lineStart, at - 1):
    if c notin {' ', '\t'}: break
    indent.add c
  let nl = if "\r\n" in packages: "\r\n" else: "\n"
  result = packages
  result.insert(entry.pretty.replace("\n", nl & indent) & "," & nl & indent, at)

proc editJson(p: PackageInfo; url, tags, downloadMethod: string) =
  var r = initRand()
  let packages = readFile("packages.json").addPackage(%*{
    "name": p.basicInfo.name,
    "url": url,
    "method": downloadMethod,
    "tags": tags.splitWhitespace(),
    "description": p.description,
    "license": p.license,
    "web": url
  }, r)
  writeFile("packages.json", packages)

proc gatherPublishData*(p: PackageInfo, o: Options):
    tuple[url, downloadMethod, tags: string] =
  ## Collects everything the user must supply to publish `p`: the repository
  ## URL and download method (derived from the *local* repository) plus the
  ## list of tags (prompted). This performs no GitHub network I/O, so it must
  ## run before the GitHub session is opened. Otherwise a slow answer to the
  ## tags prompt lets the pooled connection go stale and the PR request fails
  ## with "Connection was closed before full request has been made" (#1738).
  var url = ""
  var downloadMethod = ""
  if dirExists(os.getCurrentDir() / ".git"):
    let (output, exitCode) = doCmdEx("git ls-remote --get-url")
    if exitCode == 0:
      url = output.strip
      if url.endsWith(".git"): url.setLen(url.len - 4)
      downloadMethod = "git"
    let parsed = parseUri(url)

    if parsed.scheme == "":
      # Assuming that we got an ssh write/read URL.
      let sshUrl = parseUri("ssh://" & url)
      url = "https://" & sshUrl.hostname & "/" & sshUrl.port & sshUrl.path
    elif parsed.username != "" or parsed.password != "":
      # check for any confidential information
      # TODO: Use raiseNimbleError(msg, hintMsg) here
      raise nimbleError(
        "Cannot publish the repository URL because it contains username " &
        "and/or password. Fix the remote URL. Hint: \"git remote -v\"")

  elif dirExists(os.getCurrentDir() / ".hg"):
    downloadMethod = "hg"
    # TODO: Retrieve URL from hg.
  else:
    raise nimbleError(
         "No .git nor .hg directory found. Stopping.")

  if url.len == 0:
    url = o.promptCustom("GitHub URL of " & p.basicInfo.name & "?", "")
    if url.len == 0: userAborted()

  let tags = o.promptCustom(
    "Whitespace separated list of tags? (For example: web library wrapper)",
    ""
  )
  result = (url, downloadMethod, tags)

proc publish*(p: PackageInfo, o: Options) =
  ## Publishes the package p.
  # Gather all user-provided data (repo URL, download method, tags) up front,
  # before opening the GitHub session, so a slow answer to the tags prompt can
  # never leave the pooled connection stale (#1738).
  let (url, downloadMethod, tags) = gatherPublishData(p, o)

  let auth = getGithubAuth(o)
  var pkgsDir = getNimbleTempDir() / "nimble-packages-fork"
  if not forkExists(auth):
    createFork(auth)
    display("Info:", "Waiting 10s to let GitHub create a fork",
            priority = HighPriority)
    os.sleep(10_000)

    display("Info:", "Finished waiting", priority = LowPriority)
  if dirExists(pkgsDir):
    display("Removing", "old packages fork git directory.",
            priority = LowPriority)
    removeDir(pkgsDir)
  createDir(pkgsDir)
  cd pkgsDir:
    # Avoid git clone to prevent token from being stored in repo
    # https://github.com/blog/1270-easier-builds-and-deployments-using-git-over-https-and-oauth
    display("Copying", "packages fork into: " & pkgsDir, priority = HighPriority)
    doCmd("git init")
    # The repo will have 0 branches created at this point. So the
    # below command will always work.
    doCmd("git checkout -b " & defaultBranch)
    doCmd("git pull " & quoteShell("https://github.com/" & auth.user & "/packages"))
    # Make sure to update the fork
    display("Updating", "the fork", priority = HighPriority)
    doCmd("git pull https://github.com/nim-lang/packages.git " & defaultBranch)
    withPushToken auth.token:
      doCmd(pushCmd(auth.user, defaultBranch))

  if not dirExists(pkgsDir):
    raise nimbleError(
        "Cannot find nimble-packages-fork git repository. Cloning failed.")

  if not fileExists(pkgsDir / "packages.json"):
    raise nimbleError(
        "No packages file found in cloned fork.")

  cd pkgsDir:
    editJson(p, url, tags, downloadMethod)
    let branchName = "add-" & p.basicInfo.name & getTime().utc.format("HHmm")
    doCmd("git checkout -B " & quoteShell(branchName))
    doCmd("git commit packages.json -m " &
          quoteShell("Added package " & p.basicInfo.name))
    display("Pushing", "to remote of fork.", priority = HighPriority)
    withPushToken auth.token:
      doCmd(pushCmd(auth.user, branchName))
    let prUrl = createPullRequest(auth, p, url, branchName)
    display("Success:", "Pull request successful, check at " & prUrl , DisplayType.Success, HighPriority)
  waitFor auth.session.closeWait()
