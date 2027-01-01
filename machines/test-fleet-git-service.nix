# From the repository root (KVM):
#   FLEET_PI_CONFIG=/path/to/pi-config nix build --impure -f machines/test-fleet-git-service.nix
# Without KVM, build .driver and run bin/nixos-test-driver from a private temporary directory.
# Omit FLEET_PI_CONFIG to use the lock. The override is an absolute Git checkout path.
{
  nixpkgsSource ? null,
  piConfig ? null,
}: let
  lock = builtins.fromJSON (builtins.readFile ../flake.lock);
  locked = name: lock.nodes.${lock.nodes.${lock.root}.inputs.${name}}.locked;
  nixpkgs =
    if nixpkgsSource != null
    then nixpkgsSource
    else (builtins.fetchTree (locked "nixpkgs")).outPath;
  system = "x86_64-linux";
  pkgs = import nixpkgs {inherit system;};
  inherit (pkgs) lib;
  override = builtins.getEnv "FLEET_PI_CONFIG";
  piLock = locked "pi-config";
  lockedPi = builtins.getFlake (
    if override != ""
    then "git+file://${override}"
    else
      (builtins.fetchTree (piLock
        // {
          url =
            if lib.hasPrefix "file:./" piLock.url
            then "file:${toString ../.}/${lib.removePrefix "file:./" piLock.url}"
            else piLock.url;
        })).outPath
  );
  pi =
    if piConfig != null
    then piConfig
    else lockedPi;
  # Check the effective pi-config input (override or locked), not the nullable argument.
  hasRepoSnapshots = builtins.pathExists "${pi}/fleet/git-service/snapshot.ts";
  repoPath = "/home/repo-owner/demo";
  hiddenHomeFile = "/home/repo-owner/not-allowlisted";
  repoScope = "proj:operator-repo";
  repoModel = "anthropic-vertex/claude-sonnet-5-5";
  packages = pi.packages.${system};
  bun = "${packages.bun}/bin/bun";
  gitService = packages.fleet-git-service;
  runtime = packages.fleet-runtime;
  git = "${pkgs.git}/bin/git";
  python = "${pkgs.python3}/bin/python3";
  socketPath = "/run/fleet-git-service/git.sock";
  jobs = "/run/fleet-git-service-jobs";
  control = "/run/fleet-git-test";

  bundles = pkgs.runCommand "fleet-vm-bundles" {nativeBuildInputs = [pkgs.git];} ''
    export HOME="$TMPDIR" LC_ALL=C GIT_OPTIONAL_LOCKS=0 GIT_CONFIG_NOSYSTEM=1
    export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
    export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
    mkdir -p "$out"
    git init --initial-branch=main --template= repo
    cd repo
    printf 'before\n' > note.txt
    git add -- note.txt
    git commit -m before
    git rev-parse HEAD > "$out/base.sha"
    git bundle create --version=2 -- "$out/base.bundle" refs/heads/main
    printf 'after\n' > note.txt
    git add -- note.txt
    git commit -m after
    git bundle create --version=2 -- "$out/changed.bundle" refs/heads/main
  '';
  client = pkgs.writeText "fleet-git-vm-client.ts" ''
    import assert from 'node:assert/strict';
    import { createHash } from 'node:crypto';
    import { readFileSync } from 'node:fs';
    import { diffBundlesViaGitService, verifyBundleViaGitService } from
      '${runtime}/share/pi-config/fleet/git-service/client.ts';

    const socketPath = '${socketPath}';
    const digest = (body: Uint8Array) => createHash('sha256').update(body).digest('hex');
    function bundle(path: string) {
      const body = readFileSync(path);
      return { path, sha256: digest(body), bytes: body.length };
    }
    const base = bundle('${bundles}/base.bundle');
    const changed = bundle('${bundles}/changed.bundle');
    const [op, out] = process.argv.slice(2);
    if (op === 'verify') {
      const verified = await verifyBundleViaGitService({ socketPath, bundlePath: base.path,
        expectedSha256: base.sha256, bundleBytes: base.bytes, outBundlePath: out, timeoutMs: 30000 });
      const saved = readFileSync(out);
      assert.deepEqual([verified.bundlePath, verified.sha256, verified.bytes, verified.expandedBytes, verified.fileCount],
        [out, digest(saved), saved.length, 7, 1]);
    } else if (op === 'diff') {
      const expectedBaseCommitSha = readFileSync('${bundles}/base.sha', 'utf8').trim();
      const diff = await diffBundlesViaGitService({ socketPath, base, changed, expectedBaseCommitSha });
      assert.equal(diff.bytes, diff.patch.length);
      assert.equal(diff.sha256, digest(diff.patch));
      assert.deepEqual(diff.changedPaths, ['note.txt']);
      process.stdout.write(diff.patch);
    } else {
      assert.fail('unknown fixture operation');
    }
  '';
  socketCheck = pkgs.writeText "fleet-git-vm-peer.py" ''
    import errno
    import socket
    import sys

    mode = sys.argv[1]
    with socket.socket(socket.AF_UNIX) as peer:
        peer.settimeout(3)
        try:
            peer.connect('${socketPath}')
        except OSError as error:
            expected = (errno.EACCES,) if mode == 'denied' else (errno.ECONNREFUSED, errno.ECONNRESET)
            assert mode != 'peer' and error.errno in expected, error
        else:
            assert mode != 'denied', 'nobody connected'
            # Never write: a service that reads first cannot reject this peer.
            try:
                assert peer.recv(1) == b"", 'unexpected reply body'
            except ConnectionResetError:
                assert mode == 'limit', 'SO_PEERCRED refusal should close without data'
  '';

  repoRouteCheck = pkgs.writeText "fleet-git-vm-route.py" ''
    import json
    import os
    import socket
    import struct
    import sys

    expected_uid = int(sys.argv[1])
    assert os.geteuid() == expected_uid and expected_uid > 0
    body = json.dumps({
        'op': 'route_dispatch',
        'input': {
            'taskId': 'vm-repo-principal', 'projectScope': '${repoScope}',
            'platform': 'linux', 'taskClass': 'repo-workspace', 'role': 'scout',
            'repo': {'repoId': 'demo', 'ref': 'HEAD'},
            'untrustedData': [{'kind': 'fixture', 'provenance': 'vm-fixture', 'data': {'body': 'fixture'}}],
        },
    }).encode('utf-8')
    with socket.socket(socket.AF_UNIX) as peer:
        peer.settimeout(25)
        peer.connect('/run/fleet-hub/control.sock')
        peer.sendall(struct.pack('!I', len(body)) + body)
        with peer.makefile('rb') as reply:
            (size,) = struct.unpack('!I', reply.read(4))
            assert 0 < size <= 262144, size
            data = reply.read(size)
            assert len(data) == size, 'short control response'
            print(json.dumps(json.loads(data)))
  '';

  fakeGit = pkgs.writeScript "fleet-vm-fake-git" ''
    #!${python}
    import errno
    import json
    import os
    from pathlib import Path
    import pwd
    import signal
    import socket
    import stat
    import subprocess
    import sys
    import time

    control = Path('${control}')
    root = Path('${jobs}')
    own = next(parent for parent in Path.cwd().parents if parent.parent == root)
    real_git = '${git}'
    sleep = '${pkgs.coreutils}/bin/sleep'
    mode = (control / 'mode').read_text().strip()

    def real():
        os.execv(real_git, [real_git, *sys.argv[1:]])

    def report(name, data):
        temporary = own / (name + '.tmp')
        temporary.write_text(json.dumps(data))
        temporary.rename(own / name)

    def hidden(operation, path):
        try:
            operation(path)
        except OSError as error:
            assert error.errno in (errno.ENOENT, errno.EACCES, errno.EPERM), error
            return True
        return False

    def until(path):
        deadline = time.monotonic() + 20
        while not path.exists():
            if time.monotonic() >= deadline:
                raise TimeoutError(path)
            time.sleep(0.02)

    if mode == 'real' or (own / 'seen').exists():
        real()

    if mode == 'probe':
        # AF_UNIX is a positive control; Linux systemd's address-family filter
        # can deny AF_INET with EAFNOSUPPORT rather than the syscall-filter EPERM.
        with socket.socket(socket.AF_UNIX):
            pass
        try:
            with socket.socket(socket.AF_INET):
                raise AssertionError('AF_INET socket opened')
        except OSError as error:
            assert error.errno in (errno.EPERM, errno.EAFNOSUPPORT), error
        paths = ('/var/lib/fleet-hub', '/run/fleet-hub', '/run/fleet-llm-proxy',
                 '/run/credentials', '/run/fleet-git-service')
        for path in map(Path, paths):
            # A bind mount of systemd's mode-000 placeholder can be stat'ed
            # at the mount point itself, but is not the original directory.
            if not hidden(Path.stat, path):
                assert stat.S_IMODE(path.stat().st_mode) == 0, path
            assert hidden(lambda p: list(p.iterdir()), path), path
            assert hidden(Path.stat, path / 'test-sentinel'), path
        report('seen', {'directory': str(own), 'networkDenied': True, 'hidden': list(paths)})
        until(own / 'release')
        real()

    details = dict(uid=os.getuid(), user=pwd.getpwuid(os.getuid()).pw_name,
                   directory=str(own))
    if mode in ('setsid', 'hold-stdout'):
        # A separate session, but still a member of the production service cgroup.
        # Only hold-stdout inherits Git's stdout pipe, and it remains open after fake Git exits.
        child = subprocess.Popen([sleep, '7777' if mode == 'setsid' else '120'],
                                 start_new_session=True, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL if mode == 'setsid' else None)
        assert os.getsid(child.pid) == child.pid
    report('seen', details)

    if mode == 'setsid':
        peers = control / 'peers'
        until(peers)
        [peer] = [entry for entry in json.loads(peers.read_text()) if entry['directory'] != str(own)]
        visible_dirs = sorted(entry.name for entry in root.iterdir())
        assert visible_dirs == [own.name], visible_dirs
        assert (own / 'seen').is_file()
        assert hidden(Path.stat, Path(peer['directory'])), 'peer directory stat succeeded'
        assert hidden(Path.read_bytes, Path(peer['directory']) / 'seen'), 'peer file read succeeded'

        # Positive signal control, then try the peer's PID observed by VM root.
        os.kill(child.pid, signal.SIGCONT)
        try:
            os.kill(peer['hostSleep'], signal.SIGCONT)
        except ProcessLookupError as error:
            assert error.errno == errno.ESRCH, error
            peer_signal_errno = error.errno
        else:
            raise AssertionError('peer host PID could be signaled')

        def is_fixture_sleep(process):
            try:
                args = (process / 'cmdline').read_bytes().split(b'\x00')
            except OSError as error:
                if error.errno in (errno.ENOENT, errno.ESRCH, errno.EACCES, errno.EPERM):
                    return False
                raise
            return args == [os.fsencode(sleep), b'7777', b""]

        assert is_fixture_sleep(Path(f'/proc/{child.pid}')), 'own sleep is not visible'
        report('isolated', {'visibleDirectories': visible_dirs, 'peerSignalErrno': peer_signal_errno,
                            'visibleSleepCount': sum(
            is_fixture_sleep(entry) for entry in Path('/proc').iterdir() if entry.name.isdecimal()
        )})
        until(own / 'release')
        child.terminate()
        assert child.wait(timeout=2) == -15
        real()
    elif mode == 'hold-stdout':
        until(own / 'release')
        sys.exit(0)
    elif mode == 'oom':
        until(control / 'allocate')
        # Allocate and touch bounded anonymous memory, independent of host disk/swap.
        arena = []
        for _ in range(24):
            chunk = bytearray(8 * 1024 * 1024)
            chunk[::4096] = b'x' * (len(chunk) // 4096)
            arena.append(chunk)
        raise AssertionError('128 MiB memory limit did not stop the fixture')
    else:
        raise AssertionError('unknown fake Git mode')
  '';
  # Run as VM root: cgroup.procs and /proc here are in the VM's initial PID
  # namespace, not the service's private namespace.
  hostJobProcesses = pkgs.writeText "fleet-git-vm-host-processes.py" ''
    import json
    import os
    from pathlib import Path
    import sys

    result = {'fake': [], 'sleep': []}
    for pid in map(int, Path('/sys/fs/cgroup' + sys.argv[1], 'cgroup.procs').read_text().split()):
        try:
            args = Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\x00')
        except FileNotFoundError:
            continue
        if args[:2] == [os.fsencode('${python}'), os.fsencode('${fakeGit}')]:
            result['fake'].append(pid)
        elif args in ([os.fsencode('${pkgs.coreutils}/bin/sleep'), duration, b""]
                      for duration in (b'7777', b'120')):
            result['sleep'].append(pid)
    print(json.dumps(result))
  '';
  # The packaged bin wrapper fixes FLEET_GIT_BIN unconditionally. Use its same
  # packaged main.ts and Bun flags here, changing only the Git dependency.
  hostilePackage = pkgs.writeShellScriptBin "fleet-git-service" ''
    export FLEET_GIT_BIN=${fakeGit}
    exec ${bun} --no-env-file --no-install --config=${gitService}/share/pi-config/fleet/cli/bunfig.toml \
      ${gitService}/share/pi-config/fleet/git-service/main.ts "$@"
  '';
  common = {
    imports = [../modules/services/fleet-git-service.nix ../modules/services/fleet-hub.nix];
    system.stateVersion = "26.05";
    virtualisation = {
      memorySize = 1024;
      qemu.forceAccel = false;
      restrictNetwork = true;
      vlans = [];
    };
    environment.systemPackages = [pkgs.git pkgs.util-linux];
    systemd.tmpfiles.rules = [
      "d ${control} 0755 root root -"
      "d /run/fleet-git-client 0750 fleet-hub fleet-hub -"
    ];
    services.fleetGitService.enable = true;
    services.fleetHub = {
      enable = true;
      allowedClientUids = [1000];
      vertexCredentialsFile = "/run/fleet-test-vertex/vertex.json";
      vertexProject = "fixture-project";
      workersJson = pkgs.writeText "fleet-git-test-workers.json" "[]";
      allowedModelsJson = pkgs.writeText "fleet-git-test-policy.json" (builtins.toJSON {
        allowedModels = [
          {
            provider = "anthropic-vertex";
            modelId = "claude-sonnet-5-5";
            vertexModelId = "claude-sonnet-5-5";
            maxTokens = 512;
          }
        ];
        maxConcurrentStreams = 1;
        maxRequestsPerTask = 1;
        maxInputTokensPerTask = 4096;
        maxOutputTokensPerTask = 512;
      });
    };
    systemd.services.fleet-test-vertex = {
      before = ["fleet-llm-proxy.service"];
      requiredBy = ["fleet-llm-proxy.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = "fleet-test-vertex";
        RuntimeDirectoryMode = "0700";
      };
      path = [pkgs.openssl pkgs.jq];
      script = ''
        umask 077
        cd /run/fleet-test-vertex
        openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out vertex.pem 2>/dev/null
        jq -n --rawfile pem vertex.pem \
          '{type:"service_account",project_id:"fixture-project",client_email:"not-real@example.invalid",private_key:$pem}' \
          > vertex.json
        rm -- vertex.pem
      '';
    };
  };
in
  pkgs.testers.runNixOSTest {
    name = "fleet-git-service";
    globalTimeout = 360;
    node.specialArgs.inputs.pi-config = pi;
    nodes.clean = {
      imports =
        [common]
        ++ lib.optional hasRepoSnapshots {
          users.users.route-client = {
            isNormalUser = true;
            uid = 1000;
            extraGroups = ["fleet-hub"];
          };
          users.users.repo-owner = {
            isNormalUser = true;
            uid = 1002;
            homeMode = "755";
          };
          users.groups.fleet-recycler = {};
          users.users.fleet-recycler = {
            isSystemUser = true;
            group = "fleet-recycler";
          };
          services.fleetGitService.repos.demo = repoPath;
          # Check visibility inside systemd's real job sandbox without replacing
          # the Git service executable or granting it any extra access.
          systemd.services."fleet-git-service@".serviceConfig.ExecStartPre = pkgs.writeShellScript "fleet-git-vm-home-mask" ''
            test -r ${repoPath}/note.txt && test ! -e ${hiddenHomeFile}
          '';
          services.fleetHub = {
            dedicatedOperatorUser = true;
            routePolicyJson = builtins.toFile "fleet-git-vm-route-policy.json" (builtins.toJSON {
              maxTasksPer24h = 50;
              grants = [
                {
                  uid = 1000;
                  projectScope = repoScope;
                  model = repoModel;
                  taskClasses = ["text" "scratch-workspace"];
                }
              ];
            });
            operatorRepoGrants = [
              {
                projectScope = repoScope;
                model = repoModel;
                repos = ["demo"];
                refs = ["HEAD"];
                maxTasksPer24h = 50;
              }
            ];
            # The hub requires an eligible worker before snapshotting. Use a
            # configured Linux workspace worker with no SSH listener in this VM;
            # the real dispatch should fail only downstream of successful staging.
            recyclers = [
              {
                workerId = "route-fixture";
                unit = "microvm@route-fixture.service";
              }
            ];
            workersJson = lib.mkForce (pkgs.writeText "fleet-git-vm-route-workers.json" (builtins.toJSON [
              {
                workerId = "route-fixture";
                agentRole = "fixture";
                isolationProfile = "shareless-vm";
                platform = "linux";
                toolProfile = "workspace";
                ssh = {
                  hostAlias = "127.0.0.1";
                  knownHostsFile = "${pkgs.emptyFile}";
                  connectTimeoutSec = 2;
                };
              }
            ]));
          };
        };
      services.fleetHub.enableArtifacts = true;
      users.users.git-peer = {
        isNormalUser = true;
        uid = 1001;
        extraGroups = ["fleet-hub-git"];
      };
    };
    nodes.hostile = {
      imports = [common];
      services.fleetHub.enableArtifacts = true;
      # Exercise cgroup OOM without the test instrumentation panicking the VM.
      boot.kernel.sysctl."vm.panic_on_oom" = lib.mkForce 0;
      services.fleetGitService = {
        package = hostilePackage;
        maxConnections = 2;
        runtimeMaxSec = 15;
        memoryMax = "128M";
      };
    };
    testScript = ''
      import errno
      import json
      import shlex
      from pathlib import PurePosixPath

      sock = 'fleet-git-service.socket'
      hub = 'fleet-hub.service'
      jobs = '${jobs}'
      control = '${control}'
      work = '/run/fleet-git-client'
      client = '${bun} ${client}'
      wire = '${python} ${socketCheck}'
      as_hub = 'runuser -u fleet-hub --'
      empty = f'(test ! -e {jobs} || test -z "$(ls -A -- {jobs})")'
      ready = 'test -S /run/fleet-hub/control.sock && test -S ${socketPath}'

      def prop(node, unit, key):
          return node.succeed(f'systemctl show --value -p {key} {shlex.quote(unit)}').strip()

      def wait(node, command, timeout=30):
          node.wait_until_succeeds(command, timeout=timeout)

      def mode(name):
          hostile.succeed(f'printf %s {name} > {control}/mode')

      def verify_output(node, name):
          output = f'{work}/{name}.bundle'
          repo = f'{work}/{name}-repo'
          node.succeed(f'git clone --quiet --branch main -- {output} {repo}')
          assert node.succeed(f'git -C {repo} show HEAD:note.txt') == 'before\n'
          assert node.succeed(f'git -C {repo} ls-tree --name-only -r HEAD') == 'note.txt\n'
          assert node.succeed(f'git -C {repo} rev-list --count HEAD').strip() == '1'
          wait(node, empty)

      def verify(node, name):
          node.succeed(f'{as_hub} {client} verify {work}/{name}.bundle')
          verify_output(node, name)

      def launch(name):
          hostile.succeed(f'systemd-run --no-block --remain-after-exit --unit={name} '
                          f'--property=User=fleet-hub {client} verify {work}/{name}.bundle')

      def seen(count):
          wait(hostile, f'test "$(find {jobs} -mindepth 2 -maxdepth 2 -name seen | wc -l)" = {count}', timeout=7)
          return [json.loads(line) for line in hostile.succeed(f'for marker in {jobs}/*/seen; do cat "$marker"; echo; done').splitlines()]

      def job_unit(entry):
          directory = PurePosixPath(entry['directory'])
          assert directory.parent == PurePosixPath(jobs), directory
          # RuntimeDirectory uses %i (the escaped systemd instance name).
          return f'fleet-git-service@{directory.name}.service'

      def job_processes(unit):
          group = prop(hostile, unit, 'ControlGroup')
          assert group.startswith('/') and PurePosixPath(group).name == unit, group
          return json.loads(hostile.succeed(f'${python} ${hostJobProcesses} {shlex.quote(group)}'))

      def gone(pid):
          return f'test ! -e /proc/{pid}'

      def finished(name, result):
          wait(hostile, f'test "$(systemctl show -p Result --value {name})" = {result}')
          hostile.succeed(f'test ! -e {work}/{name}.bundle')

      start_all()
      for node in (clean, hostile):
          node.wait_for_unit(hub)
          node.wait_for_unit(sock)
          wait(node, ready)

      ${lib.optionalString hasRepoSnapshots ''
        with subtest('UID 1000 cannot stage a repo; fleet-operator dispatches after a real snapshot'):
            clean.succeed('runuser -u repo-owner -- git clone --quiet --branch main -- ${bundles}/base.bundle ${repoPath}')
            clean.succeed('install -m 0644 /dev/null ${hiddenHomeFile}')
            clean.succeed('runuser -u nobody -- test -r ${hiddenHomeFile}')
            route = '${python} ${repoRouteCheck}'
            before = int(prop(clean, sock, 'NAccepted'))
            denied = json.loads(clean.succeed(f'runuser -u route-client -- {route} 1000'))
            assert denied['ok'] is False and denied['error']['code'] == 'UNAUTHORIZED', denied
            assert int(prop(clean, sock, 'NAccepted')) == before, 'denial started a Git service job'

            operator_uid = int(clean.succeed('id -u fleet-operator'))
            assert operator_uid not in (0, 1000), operator_uid
            allowed = json.loads(clean.succeed(f'runuser -u fleet-operator -- {route} {operator_uid}'))
            # A dispatch result rather than a control error proves staging succeeded.
            # The socket count proves the real Git service handled the snapshot.
            assert allowed['ok'] is True, allowed
            result = allowed['result']
            assert (result['taskId'], result['state'], result['error']['code']) == (
                'vm-repo-principal', 'failed', 'WORKER_UNREACHABLE',
            ), result
            assert int(prop(clean, sock, 'NAccepted')) == before + 1
            wait(clean, empty)
      ''}

      with subtest('real package verifies and diffs through the Unix socket as fleet-hub'):
          verify(clean, 'clean')
          repo = f'{work}/clean-repo'
          clean.succeed(f'{as_hub} {client} diff > {work}/change.patch')
          clean.succeed(f'git -C {repo} apply --check -- {work}/change.patch && git -C {repo} apply -- {work}/change.patch')
          assert clean.succeed(f'git -C {repo} status --porcelain --untracked-files=all') == ' M note.txt\n'
          assert clean.succeed(f'cat {repo}/note.txt') == 'after\n'
          wait(clean, empty)

      with subtest('Unix permissions and pre-read SO_PEERCRED check'):
          assert clean.succeed('stat -c "%a %U:%G" /run/fleet-git-service').strip() == '750 root:fleet-hub-git'
          clean.succeed(f'runuser -u nobody -- {wire} denied')
          clean.succeed(f'runuser -u git-peer -- {wire} peer')
          clean.succeed("journalctl --no-pager -o cat -u 'fleet-git-service@*.service' | "
                        "grep -Fx 'git-service: refused op=unknown code=UNAUTHORIZED detail=PEER_REFUSED'")
          wait(clean, empty)

      with subtest('hostile Git cannot open AF_INET or see the hub and credential paths'):
          paths = ['/var/lib/fleet-hub', '/run/fleet-hub', '/run/fleet-llm-proxy',
                   '/run/credentials', '/run/fleet-git-service']
          hostile.succeed('mkdir -p /run/credentials')
          for path in paths:
              hostile.succeed(f'test -d {path} && touch {path}/test-sentinel')
          mode('probe')
          launch('test-probe')
          [entry] = seen(1)
          assert entry['networkDenied'] is True and entry['hidden'] == paths, entry
          hostile.succeed(f'touch {shlex.quote(entry["directory"] + "/release")}')
          wait(hostile, 'test "$(systemctl show -p SubState --value test-probe)" = exited')
          verify_output(hostile, 'test-probe')

      with subtest('two isolated jobs, refused third connection, and independent cgroup teardown'):
          mode('setsid')
          launch('test-first')
          [initial] = seen(1)
          launch('test-second')
          both = seen(2)
          [first] = [entry for entry in both if entry['directory'] == initial['directory']]
          [second] = [entry for entry in both if entry['directory'] != initial['directory']]
          assert all(entry['uid'] > 0 for entry in both), both
          assert all(0 < len(entry['user']) <= 31 for entry in both), both
          assert first['directory'] != second['directory'], both
          first_unit, second_unit = job_unit(first), job_unit(second)
          for entry in both:
              [entry['hostSleep']] = job_processes(job_unit(entry))['sleep']
          assert first['hostSleep'] != second['hostSleep'], both
          hostile.succeed(f'kill -0 {first["hostSleep"]} {second["hostSleep"]}')
          hostile.succeed(f'printf %s {shlex.quote(json.dumps(both))} > {control}/peers.tmp && mv {control}/peers.tmp {control}/peers')
          for entry in both:
              marker = shlex.quote(entry['directory'] + '/isolated')
              wait(hostile, f'test -f {marker}', timeout=5)
              assert json.loads(hostile.succeed(f'cat {marker}')) == {
                  'visibleDirectories': [PurePosixPath(entry['directory']).name],
                  'visibleSleepCount': 1, 'peerSignalErrno': errno.ESRCH,
              }
          assert prop(hostile, sock, 'NConnections') == '2'
          refused = int(prop(hostile, sock, 'NRefused'))
          hostile.succeed(f'{as_hub} {wire} limit')
          assert int(prop(hostile, sock, 'NRefused')) == refused + 1
          main_pid = int(prop(hostile, first_unit, 'MainPID'))
          assert main_pid > 1
          hostile.succeed(f'kill -KILL {main_pid}')
          wait(hostile, f'{gone(main_pid)} && {gone(first["hostSleep"])} && test ! -e {shlex.quote(first["directory"])}', timeout=5)
          release = shlex.quote(second['directory'] + '/release')
          assert prop(hostile, second_unit, 'ActiveState') == 'active'
          hostile.succeed(f'kill -0 {second["hostSleep"]} && touch {release}')
          wait(hostile, 'test "$(systemctl show -p SubState --value test-second)" = exited')
          finished('test-first', 'exit-code')
          wait(hostile, gone(second['hostSleep']))
          verify_output(hostile, 'test-second')

      with subtest('stdout held open until RuntimeMaxSec, then whole cgroup and directory gone'):
          mode('hold-stdout')
          launch('test-hold')
          [entry] = seen(1)
          unit = job_unit(entry)
          processes = job_processes(unit)
          [fake_pid] = processes['fake']
          [sleep_pid] = processes['sleep']
          hostile.succeed(f'touch {shlex.quote(entry["directory"] + "/release")}')
          wait(hostile, f'{gone(fake_pid)} && test -e /proc/{sleep_pid}/fd/1', timeout=5)
          assert prop(hostile, unit, 'ActiveState') == 'active'
          wait(hostile, f'test "$(systemctl show -p Result --value {shlex.quote(unit)})" = timeout')
          finished('test-hold', 'exit-code')
          wait(hostile, f'{gone(sleep_pid)} && {empty}')
          mode('real')
          verify(hostile, 'after-timeout')

      with subtest('over-limit allocation stays in the job cgroup and the socket recovers'):
          mode('oom')
          launch('test-oom')
          [entry] = seen(1)
          unit = job_unit(entry)
          [fake_pid] = job_processes(unit)['fake']
          assert prop(hostile, unit, 'MemoryMax') == str(128 * 1024 * 1024)
          hostile.succeed(f'touch {control}/allocate')
          wait(hostile, f'test "$(systemctl show -p Result --value {shlex.quote(unit)})" = oom-kill')
          finished('test-oom', 'exit-code')
          wait(hostile, f'{gone(fake_pid)} && {empty}')
          hostile.succeed(f'systemctl is-active {hub} && systemctl is-active {sock}')
          mode('real')
          verify(hostile, 'after-oom')

      with subtest('the real hub is active with artifacts and no direct Git environment'):
          clean.succeed(f'systemctl is-active {hub} && test -S /run/fleet-hub/control.sock')
          pid = int(prop(clean, hub, 'MainPID'))
          assert pid > 1
          env = f'tr "\\000" "\\n" </proc/{pid}/environ'
          clean.succeed(f'{env} | grep -Fxq FLEET_ARTIFACT_DIR=/var/lib/fleet-hub/artifacts')
          clean.succeed(f'{env} | grep -Fxq FLEET_GIT_SERVICE_SOCKET=${socketPath}')
          clean.fail(f'{env} | grep -q "^FLEET_GIT_BIN="')
    '';
  }
