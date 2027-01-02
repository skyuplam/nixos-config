# From the repository root (KVM):
#   FLEET_PI_CONFIG=/path/to/pi-config nix build --impure -f machines/test-fleet-recycler.nix recycler wipe limits dual triple
# Without KVM, build the driver and run it outside the sandbox (repeat with wipe.driver and limits.driver):
#   FLEET_PI_CONFIG=/path/to/pi-config nix build --impure -f machines/test-fleet-recycler.nix recycler.driver -o /tmp/fleet-recycler-driver
#   (cd "$(mktemp -d)" && XDG_RUNTIME_DIR="$PWD" /tmp/fleet-recycler-driver/bin/nixos-test-driver)
# Omit FLEET_PI_CONFIG to use the lock. The flake runs the tests as checks on a KVM host:
#   nix build .#checks.x86_64-linux.fleet-recycler .#checks.x86_64-linux.fleet-recycler-wipe .#checks.x86_64-linux.fleet-guest-limits
# The override is an absolute Git checkout path; tracked working-tree edits are included.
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
  # The lock stores a git file URL relative to the repository, not to this file.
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
  runtime = pi.packages.${system}.fleet-runtime;
  client = pkgs.writeText "fleet-vm-client.ts" ''
    import { dispatchFleetTask, routeFleetTask, getFleetTaskStatus, getWorkerClaimStatus, getPendingRecycle, confirmWorkerRecycled } from
      '${runtime}/share/pi-config/agent/extensions/fleet-client/client.ts';
    import { FleetProtocolError } from
      '${runtime}/share/pi-config/agent/lib/fleet-protocol/index.ts';
    const [op, arg, scope, taskId, workerId = 'fleet-linux'] = process.argv.slice(2);
    const socket = '/run/fleet-hub/control.sock';
    const launchModel = 'anthropic-vertex/claude-sonnet-5-5';
    try {
      let reply;
      switch (op) {
        case 'dispatch': reply = await dispatchFleetTask(socket, {
          taskId: arg, workerId, launchModel, allowedModels: [launchModel],
          projectScope: 'proj:fleet-vm-test', templateId: 'readonly-audit',
          leaseMs: 30000, tokenBudget: { maxInput: 4096, maxOutput: 512 }, untrustedData: [],
        }); break;
        case 'route': reply = await routeFleetTask(socket, {
          taskId: taskId ?? 'routed', projectScope: scope, platform: arg, taskClass: 'text',
          untrustedData: [{ kind: 'user_prompt', provenance: 'orchestrator_llm', data: 'fixture' }],
        }); break;
        case 'status': reply = await getFleetTaskStatus(socket, arg); break;
        case 'claim': reply = await getWorkerClaimStatus(socket, workerId); break;
        case 'pending': reply = await getPendingRecycle(socket, workerId); break;
        case 'confirm': reply = await confirmWorkerRecycled(socket, { workerId, generation: Number(arg) }); break;
        default: throw new Error('unknown fixture operation');
      }
      console.log(JSON.stringify({reply}));
    } catch (error) {
      if (!(error instanceof FleetProtocolError)) throw error;
      console.log(JSON.stringify({error: error.code, retryable: error.retryable}));
    }
  '';
  socketClient = pkgs.writeText "fleet-test-socket.py" ''
    import errno
    import os
    import socket
    import sys
    import tempfile

    mode = sys.argv[1]
    path = sys.argv[2] if len(sys.argv) == 3 else "/run/fleet-vm-restart.sock"
    if mode == "tamper":
        def denied(operation, *args):
            try:
                operation(*args)
            except OSError as error:
                assert error.errno in (errno.EACCES, errno.EPERM), error
            else:
                raise AssertionError(f"{operation.__name__} changed the socket path")

        with tempfile.TemporaryDirectory(dir="/run/fleet-test-peer") as directory:
            with socket.socket(socket.AF_UNIX) as replacement:
                source = directory + "/replacement.sock"
                replacement.bind(source)
                denied(os.unlink, path)
                denied(os.replace, source, path)
    elif mode == "flood":
        completed = 0
        # Queue clients faster than the accepting manager can drain them.
        for _ in range(3000):
            with socket.socket(socket.AF_UNIX) as client:
                client.setblocking(False)
                try:
                    client.connect(path)
                except OSError as error:
                    assert isinstance(error, TimeoutError) or error.errno in (
                        errno.EAGAIN, errno.ECONNREFUSED, errno.ECONNRESET
                    ), error
                else:
                    completed += 1
        assert completed > 0
        print(completed)
    else:
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(60)
            try:
                client.connect(path)
            except PermissionError as error:
                assert mode == "denied" and error.errno == errno.EACCES, error
            else:
                assert mode != "denied", "unauthorized peer connected"
                if mode == "junk":
                    client.sendall(b"microvm@other.service\x00ignore-dependencies\n")
                if mode != "disconnect":
                    response = b""
                    try:
                        while chunk := client.recv(4):
                            response += chunk
                            assert len(response) <= 3, response
                    except ConnectionResetError:
                        # Linux can reset a peer that wrote unread data. A
                        # read-only client must receive a clean EOF instead.
                        if mode != "junk":
                            raise
                    assert b"ok\n".startswith(response), response
                    print(response.hex())
  '';
  # Evaluate the real host module's VM definition and then just its initrd
  # and disposable mounts; no microvm host, virtiofs share or secret is needed.
  guestUtils = import (nixpkgs + "/nixos/lib/utils.nix") {
    inherit lib pkgs;
    config = {};
  };
  evaluateGuest = inputs: vm:
    (lib.evalModules {
      specialArgs = {inherit inputs;};
      modules = [
        ../machines/sandboxvm/fleet-nixos-guest.nix
        {
          options = {
            sandboxvm = lib.mkOption {type = lib.types.attrs;};
            microvm.vms = lib.mkOption {type = lib.types.lazyAttrsOf lib.types.raw;};
            assertions = lib.mkOption {type = lib.types.listOf lib.types.raw;};
          };
          config.sandboxvm.vms.fixture = {os = "fleet-nixos";} // vm;
        }
      ];
    }).config.microvm.vms.fixture.config {
      inherit lib;
      # The shim does not launch Pi, make or jq; the VM already ships coreutils-full.
      pkgs =
        pkgs
        // {
          pi = pkgs.emptyDirectory;
          coreutils = pkgs.coreutils-full;
          gnumake = pkgs.emptyDirectory;
          jq = pkgs.emptyDirectory;
        };
      utils = guestUtils;
      config.microvm.writableStoreOverlay = "/wipe-overlay";
    };
  guest = evaluateGuest {} {id = "wipe";};
  wipeNode = broken: {
    system.stateVersion = "26.05";
    virtualisation = {
      memorySize = 768;
      qemu.forceAccel = false;
      restrictNetwork = true;
      vlans = [];
      emptyDiskImages =
        lib.mapAttrsToList (suffix: mountPoint: {
          size = 64;
          driveConfig = {
            name = "wipe-${suffix}";
            deviceExtraOpts.serial = "wipe-${suffix}";
            driveExtraOpts = lib.optionalAttrs (broken && mountPoint == "/work") {readonly = "on";};
          };
        }) {
          var = "/var";
          work = "/work";
          nix = "/wipe-overlay";
        };
      fileSystems =
        lib.genAttrs ["/var" "/work" "/wipe-overlay"] (mountPoint:
          guest.fileSystems.${mountPoint} // {fsType = "ext4";});
    };
    services.openssh.enable = true;
    boot.initrd.systemd =
      guest.boot.initrd.systemd
      // {
        # Observe PID 1 in the initrd after failure without depending on the
        # stage-2 test backdoor, which must not come up on this boot.
        services =
          guest.boot.initrd.systemd.services
          // lib.optionalAttrs broken {
            # Disable the NixOS test instrumentation's panic on emergency so
            # the witness can query PID 1; leave the real wipe unit unchanged.
            panic-on-fail.enable = false;
            observe-wipe-failure = {
              wantedBy = ["emergency.target"];
              unitConfig.DefaultDependencies = false;
              serviceConfig = {
                Type = "oneshot";
                StandardOutput = "journal+console";
              };
              script = ''
                systemctl is-failed --quiet reset-agent-volumes.service
                test "$(systemctl show -p Result --value reset-agent-volumes.service)" = exit-code
                test "$(systemctl show -p ActiveState --value sysroot.mount)" = inactive
                test "$(systemctl show -p ActiveState --value initrd-switch-root.service)" = inactive
                echo FLEET_WIPE_BLOCKED_IN_INITRD
              '';
            };
          };
      };
  };
  limitsUid = 1234;
  limitsDir = "/run/fleet-limits";
  limitsShim = pkgs.writeScriptBin "pi-worker-shim" ''
    #!${pkgs.python3}/bin/python3
    import errno
    import json
    import os
    from pathlib import Path
    import shutil
    import signal
    import sys
    import time

    control = Path('${limitsDir}')
    MiB = 1024 * 1024

    def gate(name):
        deadline = time.monotonic() + 180
        while not (control / name).exists():
            if time.monotonic() >= deadline:
                raise TimeoutError(name)
            time.sleep(1)

    def report(data):
        print(json.dumps(data), flush=True)

    def reap(children):
        for pid in children:
            os.kill(pid, signal.SIGTERM)
        for pid in children:
            os.waitpid(pid, 0)

    assert sys.argv[1:] == ['--stdio']
    action = os.environ['SSH_ORIGINAL_COMMAND']
    if action == 'probe':
        report({'cgroup': Path('/proc/self/cgroup').read_text().strip(), 'bun': shutil.which('bun')})
    elif action == 'daemon':
        os.execvp('nix', ['nix', 'store', 'info', '--store', 'daemon'])
    elif action == 'detach':
        reader, writer = os.pipe()
        pid = os.fork()
        if pid == 0:
            os.close(reader)
            os.setsid()
            with open('/dev/null', 'r+b', buffering=0) as sink:
                for fd in (0, 1, 2):
                    os.dup2(sink.fileno(), fd)
            signal.alarm(240)
            os.write(writer, b'1')
            os.close(writer)
            while True:
                signal.pause()
        os.close(writer)
        assert os.read(reader, 1) == b'1'
        os.close(reader)
        report({'detached': pid})
        gate('detach.release')
    else:
        assert action in ('pids', 'memory', 'home')
        report({'ready': True, 'cgroup': Path('/proc/self/cgroup').read_text().strip()})
        gate(action + '.go')
        if action == 'pids':
            children = []
            error = None
            try:
                for _ in range(1088):
                    try:
                        pid = os.fork()
                    except OSError as failure:
                        error = failure.errno
                        break
                    if pid == 0:
                        signal.alarm(240)
                        while True:
                            signal.pause()
                    children.append(pid)
                started = len(children)
                # Leave most processes alive but free slots for an independent
                # SSH session after observing the failing fork at saturation.
                reap(children[-24:])
                del children[-24:]
                report({'started': started, 'eagain': error == errno.EAGAIN})
                gate('pids.release')
            finally:
                reap(children)
        elif action == 'memory':
            pid = os.fork()
            if pid == 0:
                signal.alarm(180)
                Path('/proc/self/oom_score_adj').write_text('1000\n')
                # Fault in real pages. Hard ceiling independent of limit under test.
                allocations = [bytearray(b'x' * (4 * MiB)) for _ in range(250)]
                os._exit(0)
            _, status = os.waitpid(pid, 0)
            report({'sigkill': os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL})
            gate('memory.release')
        elif action == 'home':
            home = Path('/home/agent')
            space = os.statvfs(home)
            sample = home / 'limits-test-data'
            # posix_fallocate actually charges space (unlike truncate). Do
            # not stream >512 MiB through SSH or burn CPU copying the bytes.
            with sample.open('xb') as file:
                os.posix_fallocate(file.fileno(), 0, 511 * MiB)
                allocated = os.fstat(file.fileno()).st_blocks * 512
                try:
                    os.posix_fallocate(file.fileno(), 511 * MiB, 2 * MiB)
                except OSError as failure:
                    full = failure.errno == errno.ENOSPC
                else:
                    full = False
                report({'total': space.f_blocks * space.f_frsize, 'allocated': allocated, 'enospc': full})
                gate('home.release')
            sample.unlink()
  '';
  limitsGuest = evaluateGuest {pi-config = pi;} {
    id = "limits";
    sshHostKeyFileName = "limits_host_ed25519_key";
    sshHostPublicKey = "ssh-ed25519 placeholder";
    fleetNixos = {
      profile = "standard";
      agentUid = limitsUid;
      agentGid = limitsUid;
      forcedCommandAuthorizedKey = "ssh-ed25519 LIMITS_CLIENT_KEY";
      fleetRuntimePackage = limitsShim;
    };
  };
  limitsNode = {config, ...}: {
    # The test harness defaults to panic even on cgroup OOM. Keep global
    # OOM fatal, but let the kernel kill just the over-limit allocation.
    boot.kernel.sysctl."vm.panic_on_oom" = lib.mkForce 1;
    # Omit the microVM transport and volumes; run the guest's actual login
    # configuration and tmpfs under QEMU, with local ephemeral SSH fixtures.
    inherit (limitsGuest) users security nix;
    environment =
      limitsGuest.environment
      // {
        etc = (limitsGuest.environment.etc or {}) // {"ssh/authorized_keys.d/agent".enable = false;};
      };
    services = {inherit (limitsGuest.services) openssh logind;};
    systemd =
      removeAttrs limitsGuest.systemd ["network" "services"]
      // {
        services = {
          inherit (limitsGuest.systemd.services) nix-daemon sshd;
          fleet-limits-credentials = {
            requiredBy = ["sshd.service"];
            before = ["sshd.service"];
            path = [pkgs.openssh];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              install -d -m 0755 ${limitsDir}
              install -d -m 0700 /var/lib/ssh ${limitsDir}/keys
              ssh-keygen -q -t ed25519 -N "" -f /var/lib/ssh/limits_host_ed25519_key
              ssh-keygen -q -t ed25519 -N "" -f ${limitsDir}/keys/client
              { printf '127.0.0.1 '; cat /var/lib/ssh/limits_host_ed25519_key.pub; } > ${limitsDir}/keys/known_hosts
              client=$(cut -d ' ' -f2 ${limitsDir}/keys/client.pub)
              # Replace only the dummy public-key body in the guest's real file.
              sed "s|LIMITS_CLIENT_KEY|$client|" ${config.environment.etc."ssh/authorized_keys.d/agent".source} > ${limitsDir}/keys/authorized
              install -D -m 0444 ${limitsDir}/keys/authorized /etc/ssh/authorized_keys.d/agent
            '';
          };
        };
      };
    system.stateVersion = "26.05";
    virtualisation = {
      memorySize = 1280;
      fileSystems."/home/agent" = limitsGuest.fileSystems."/home/agent";
      qemu.forceAccel = false;
      restrictNetwork = true;
      vlans = [];
    };
  };
  # Public test identity, reproducible from a public label inside the VM.
  # The private format is created under /run, not embedded in Nix or put in the store.
  recyclerDarwinWorkerPublic = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFfv20BNq34LbqLO9f8D25lpluD6rhLrbApa1DvbJu3V";
  recyclerDarwinWorkerKeygen =
    pkgs.writers.writePython3 "fixture-darwin-keygen" {
      libraries = [pkgs.python3Packages.cryptography];
    } ''
      import hashlib
      import pathlib
      import sys
      from cryptography.hazmat.primitives import serialization
      from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

      label = (b"fleet-recycler triple public test identity; "
               b"never authorize outside this fixture")
      identity = Ed25519PrivateKey.from_private_bytes(hashlib.sha256(label).digest())
      pathlib.Path(sys.argv[1]).write_bytes(identity.private_bytes(
          serialization.Encoding.PEM, serialization.PrivateFormat.OpenSSH,
          serialization.NoEncryption(),
      ))
    '';
  multiRecycler = darwin:
    pkgs.testers.runNixOSTest {
      name = "fleet-${
        if darwin
        then "triple"
        else "dual"
      }-recycler";
      globalTimeout = 420;
      node.specialArgs.inputs.pi-config = pi;
      nodes.host = {
        imports = [../modules/services/fleet-recycler.nix ../modules/services/fleet-darwin-proxy.nix];
        system.stateVersion = "26.05";
        virtualisation = {
          memorySize = 1536;
          qemu.forceAccel = false;
          restrictNetwork = true;
          vlans = [];
        };
        users.users.operator = {
          isNormalUser = true;
          uid = 1000;
          extraGroups = ["fleet-hub"];
        };
        environment.systemPackages = [pkgs.util-linux];
        services.fleetHub = {
          enable = true;
          dedicatedOperatorUser = true;
          allowedClientUids = [1000];
          enableDarwinProxy = darwin;
          vertexCredentialsFile = "/run/fleet-fixture/vertex.json";
          vertexProject = "fixture-project";
          allowedModelsJson = pkgs.writeText "dual-recycler-policy.json" (builtins.toJSON {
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
          darwinExpectedWorkerPublicKey =
            if darwin
            then recyclerDarwinWorkerPublic
            else null;
          sshKeyFiles =
            {
              worker = "/run/fleet-fixture/worker";
            }
            // lib.optionalAttrs darwin {
              fleet-darwin-worker-key = "/run/fleet-fixture/darwin-worker";
            };
          workersJson = pkgs.writeText "dual-recycler-workers.json" (builtins.toJSON (map (worker:
            {
              agentRole = "worker";
              toolProfile = "none";
              ssh = {
                # With no SSH listener, a failed dispatch leaves a live recycle claim.
                hostAlias = "127.0.0.1";
                user = "agent";
                identityFile = "/run/credentials/fleet-hub.service/worker";
                knownHostsFile = "/run/fleet-fixture/known_hosts";
                connectTimeoutSec = 2;
                remoteCommand = ["pi-worker-shim" "--stdio"];
              };
            }
            // worker) ([
              {
                workerId = "fleet-linux";
                platform = "linux";
                isolationProfile = "shareless-vm";
              }
              {
                workerId = "fleet-windows";
                platform = "win32";
                isolationProfile = "windows-shareless-vm";
              }
            ]
            ++ lib.optional darwin {
              workerId = "fleet-darwin";
              platform = "darwin";
              isolationProfile = "darwin-shareless-vm";
              ssh = {
                hostAlias = "127.0.0.1";
                user = "agent";
                identityFile = "/run/credentials/fleet-hub.service/fleet-darwin-worker-key";
                knownHostsFile = "/run/fleet-fixture/known_hosts";
                connectTimeoutSec = 2;
                remoteCommand = ["pi-worker-shim" "--stdio"];
              };
            })));
        };
        services.fleetDarwinProxy = lib.mkIf darwin {
          enable = true;
          hostAlias = "localhost";
          # Public fixture only; the lifecycle unit below runs no SSH process.
          hostPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG9LypPynvw1PvH/KtzMb/LrsCV2UMZZtdmgoohjrbuF";
          workerPublicKey = recyclerDarwinWorkerPublic;
          vmctlKeyFile = "/run/fleet-fixture/not-used-vmctl";
          relayKeyFile = "/run/fleet-fixture/not-used-relay";
        };
        services.fleetRecycler = {
          enable = true;
          workerId = "fleet-linux";
          vmName = "fleet-test";
          darwin.enable = darwin;
          windows = {
            enable = true;
            workerId = "fleet-windows";
          };
        };
        systemd.services =
          lib.genAttrs ["microvm@fleet-test" "sandboxvm-fleet-windows"] (name: {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "exec";
              ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            };
            preStart = "echo started >> /run/${name}.starts";
          })
          // lib.optionalAttrs darwin {
            # The production recycler still targets the real unit name, but a
            # local service stands in for Tart; this test needs no Macintosh.
            sandboxvm-fleet-darwin = lib.mkForce {
              wantedBy = ["multi-user.target"];
              serviceConfig = {
                Type = "exec";
                ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
              };
              preStart = "echo started >> /run/sandboxvm-fleet-darwin.starts";
            };
            sandboxvm-fleet-darwin-recovery.enable = false;
          }
          // {
            fleet-dual-credentials = {
              requiredBy = ["fleet-hub.service" "fleet-llm-proxy.service"];
              before = ["fleet-hub.service" "fleet-llm-proxy.service"];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
              };
              path = [pkgs.openssh pkgs.jq pkgs.openssl];
              script = ''
                install -d -m 0755 /run/fleet-fixture
                umask 077
                openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out /run/fleet-fixture/vertex.pem
                jq -n --rawfile pem /run/fleet-fixture/vertex.pem \
                  '{type:"service_account",project_id:"fixture-project",client_email:"not-real@example.invalid",private_key:$pem}' \
                  > /run/fleet-fixture/vertex.json
                rm /run/fleet-fixture/vertex.pem
                ssh-keygen -q -t ed25519 -N "" -f /run/fleet-fixture/worker
                ${lib.optionalString darwin ''
                  ${recyclerDarwinWorkerKeygen} /run/fleet-fixture/darwin-worker
                  checked=$(ssh-keygen -y -f /run/fleet-fixture/darwin-worker)
                  read -r type blob _ <<<"$checked"
                  test "$type $blob" = ${lib.escapeShellArg recyclerDarwinWorkerPublic}
                ''}
                { printf '127.0.0.1 '; cat /run/fleet-fixture/worker.pub; } > /run/fleet-fixture/known_hosts
                chmod 0644 /run/fleet-fixture/known_hosts
              '';
            };
          };
      };
      testScript = ''
        import json
        import shlex

        triple = ${
          if darwin
          then "True"
          else "False"
        }

        hub = 'fleet-hub.service'
        client = '${pi.packages.${system}.bun}/bin/bun ${client}'
        socket_client = '${pkgs.python3}/bin/python3 ${socketClient}'
        workers = {
            'fleet-linux': ('microvm@fleet-test', 'fleet-recycler', '/run/fleet-vm-restart.sock'),
            'fleet-windows': ('sandboxvm-fleet-windows', 'fleet-recycler-windows', '/run/fleet-vm-restart-windows.sock'),
            ${lib.optionalString darwin "'fleet-darwin': ('sandboxvm-fleet-darwin', 'fleet-recycler-darwin', '/run/fleet-vm-restart-darwin.sock'),"}
        }

        def prop(unit, name):
            return host.succeed(f'systemctl show -p {name} --value {unit}').strip()

        def client_command(worker, op, arg="", *, peer='runuser -u operator --'):
            return f'{peer} {client} ' + shlex.join([op, arg, "", "", worker])

        def query(worker, op, arg="", *, peer='runuser -u operator --'):
            return json.loads(host.succeed(client_command(worker, op, arg, peer=peer)))

        def restart_state(unit):
            invocation = prop(unit + '.service', 'InvocationID')
            assert len(invocation) == 32 and invocation != '0' * 32, invocation
            return invocation, int(host.succeed(f'wc -l < /run/{unit}.starts'))

        host.start()
        host.wait_for_unit(hub)
        host.wait_until_succeeds('test -S /run/fleet-hub/control.sock', timeout=30)
        for unit, account, socket in workers.values():
            host.wait_for_unit(unit + '.service')
            host.wait_for_unit(account + '.service')
            host.wait_until_succeeds(f'test -S {socket}', timeout=30)

        with subtest('hub uses distinct UID and unit maps'):
            pid = prop(hub, 'MainPID')
            assert int(pid) > 1, pid
            environ = dict(line.split('=', 1) for line in host.succeed(
                f"tr '\\000' '\\n' </proc/{pid}/environ | grep '^FLEET_RECYCLER_'"
            ).splitlines())
            uids = {worker: int(host.succeed(f'id -u {account}')) for worker, (_, account, _) in workers.items()}
            assert len(set(uids.values())) == ${
          if darwin
          then "3"
          else "2"
        } and min(uids.values()) > 0, uids
            assert environ['FLEET_RECYCLER_UIDS'] == ','.join(
                f'{worker}={uid}' for worker, uid in uids.items()
            ), environ['FLEET_RECYCLER_UIDS']
            assert environ['FLEET_RECYCLER_UNITS'] == (
                'fleet-linux=fleet-recycler.service,'
                'fleet-windows=fleet-recycler-windows.service'
                ${lib.optionalString darwin "',fleet-darwin=fleet-recycler-darwin.service'"}
            ), environ['FLEET_RECYCLER_UNITS']
            assert 'FLEET_RECYCLER_UID' not in environ

        for worker, (unit, account, own_socket) in workers.items():
            others = {name: data for name, data in workers.items() if name != worker}
            for other_worker, (_, other_account, other_socket) in others.items():
                with subtest(f'{account} cannot act for {other_worker}'):
                    host.succeed(f'runuser -u {account} -- {socket_client} denied {other_socket}')
                    # Give the socket peer only the same supplementary group the unit gets.
                    peer = (f'setpriv --reuid={account} --regid={account} '
                            '--groups="$(getent group fleet-hub | cut -d: -f3)" --')
                    assert query(worker, 'pending', peer=peer) == {'reply': None}
                    for op, arg in [('pending', ""), ('confirm', "1")]:
                        assert query(other_worker, op, arg, peer=peer) == {'error': 'UNAUTHORIZED', 'retryable': False}
                    assert prop(other_account + '.service', 'User') != account

            if triple:
                with subtest(f'{account} can use only its own restart socket'):
                    before = restart_state(unit)
                    other_states = {data[0]: restart_state(data[0]) for data in others.values()}
                    assert host.succeed(f'runuser -u {account} -- {socket_client} request {own_socket}').strip() == '6f6b0a'
                    after = restart_state(unit)
                    assert after[0] != before[0] and after[1] == before[1] + 1, (before, after)
                    assert {name: restart_state(name) for name in other_states} == other_states

            with subtest(f'automatic recycle restarts only {worker}'):
                before_id, before_count = restart_state(unit)
                other_before = {data[0]: restart_state(data[0]) for data in others.values()}
                task = f'recycle-{worker}'
                result = query(worker, 'dispatch', task)['reply']
                assert (result['taskId'], result['state'], result['error']['code']) == (task, 'failed', 'WORKER_UNREACHABLE'), result
                claim = client_command(worker, 'claim', peer='runuser -u fleet-operator --')
                host.wait_until_succeeds(f"{claim} | grep -Fx " + shlex.quote('{"reply":null}'), timeout=150)
                host.wait_until_succeeds(
                    f"journalctl --no-pager -o cat -u {account}.service | grep -E 'generation=1 .*result=recycled$'", timeout=30
                )
                host.wait_for_unit(unit + '.service')
                after_id, after_count = restart_state(unit)
                assert after_id != before_id and after_count == before_count + 1, (before_id, before_count, after_id, after_count)
                assert {name: restart_state(name) for name in other_before} == other_before
      '';
    };
in {
  dual = multiRecycler false;
  triple = multiRecycler true;
  darwinKeygen = recyclerDarwinWorkerKeygen;
  recycler = pkgs.testers.runNixOSTest {
    name = "fleet-recycler";
    globalTimeout = 1100;
    node.specialArgs.inputs.pi-config = pi;
    nodes.host = {
      lib,
      pkgs,
      ...
    }: {
      imports = [../modules/services/fleet-recycler.nix];
      system.stateVersion = "26.05";
      virtualisation = {
        memorySize = 1536;
        qemu.forceAccel = false;
        restrictNetwork = true;
        vlans = [];
      };
      users.users.operator = {
        isNormalUser = true;
        uid = 1000;
        extraGroups = ["fleet-hub"];
      };
      users.users.outsider = {
        isNormalUser = true;
        uid = 1001;
        homeMode = "0755";
      };
      users.users.fleet-notify-test = {
        isNormalUser = true;
        uid = 1002;
        linger = true;
      };
      environment.systemPackages = [pkgs.util-linux];
      services.resolved.enable = true;
      systemd.tmpfiles.rules = ["d /run/fleet-test-peer 0700 fleet-recycler fleet-recycler -"];
      # Earlier than default priority, but later than the module's mkBefore.
      # An absent deny or wrong order must not silently pass on default policy.
      security.polkit.extraConfig = lib.mkOrder 750 ''
        polkit.addRule(function(action, subject) {
          if (subject.user === "fleet-recycler") return polkit.Result.YES;
        });
      '';
      # The NixOS sudoers derivation checks this with visudo at build time.
      security.sudo.enable = true;
      security.sudo.extraConfig = "Defaults>fleet-operator timestamp_timeout=0\n";
      services.fleetHub = {
        enable = true;
        dedicatedOperatorUser = true;
        allowedClientUids = [1000];
        operatorUids = [];
        vertexCredentialsFile = "/run/fleet-fixture/vertex.json";
        vertexProject = "fixture-project";
        allowedModelsJson = pkgs.writeText "test-fleet-policy.json" (builtins.toJSON {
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
        routePolicyJson = pkgs.writeText "test-fleet-route-policy.json" (builtins.toJSON {
          maxTasksPer24h = 500;
          grants = [
            {
              uid = 1000;
              projectScope = "proj:auto-route";
              taskClasses = ["text"];
              model = "anthropic-vertex/claude-sonnet-5-5";
            }
          ];
        });
        sshKeyFiles.worker = "/run/fleet-fixture/worker";
        workersJson = pkgs.writeText "test-fleet-workers.json" (builtins.toJSON [
          {
            workerId = "fleet-linux";
            agentRole = "worker";
            isolationProfile = "shareless-vm";
            platform = "linux";
            ssh = {
              # No ssh server: a terminal transport failure still claims a generation.
              hostAlias = "127.0.0.1";
              user = "agent";
              identityFile = "/run/credentials/fleet-hub.service/worker";
              knownHostsFile = "/run/fleet-fixture/known_hosts";
              connectTimeoutSec = 2;
              remoteCommand = ["pi-worker-shim" "--stdio"];
            };
          }
        ]);
      };
      services.fleetRecycler = {
        enable = true;
        workerId = "fleet-linux";
        vmName = "fleet-test";
        notifyUser = "fleet-notify-test";
      };
      systemd.services = {
        fleet-test-notification-receiver = {
          environment.DBUS_SESSION_BUS_ADDRESS = "unix:path=/run/user/1002/bus";
          script = ''
            exec ${pkgs.python3.withPackages (ps: [ps.dbus-next])}/bin/python3 ${pkgs.writeText "fleet-notification-receiver.py" ''
              import asyncio
              import json

              from dbus_next import NameFlag, RequestNameReply
              from dbus_next.aio import MessageBus
              from dbus_next.service import ServiceInterface, method

              NAME = "org.freedesktop.Notifications"

              class Receiver(ServiceInterface):
                  def __init__(self, output):
                      super().__init__(NAME)
                      self.output = output
                      self.count = 0

                  @method()
                  def GetCapabilities(self) -> "as":
                      return ["body"]

                  @method()
                  def GetServerInformation(self) -> "ssss":
                      return ["Fleet test receiver", "NixOS test", "1", "1.2"]

                  @method()
                  def Notify(self, app: "s", replaces: "u", icon: "s", summary: "s",
                             body: "s", actions: "as", hints: "a{sv}", timeout: "i") -> "u":
                      urgency = hints.get("urgency")
                      self.output.write(json.dumps({
                          "summary": summary,
                          "body": body,
                          "urgency": [urgency.signature, urgency.value] if urgency else None,
                      }) + "\n")
                      self.output.flush()
                      self.count += 1
                      return self.count

              async def main():
                  bus = await MessageBus().connect()
                  with open("/run/fleet-test-notifications/notify.jsonl", "x", encoding="utf-8") as output:
                      bus.export("/org/freedesktop/Notifications", Receiver(output))
                      assert await bus.request_name(NAME, NameFlag.DO_NOT_QUEUE) == RequestNameReply.PRIMARY_OWNER
                      await bus.wait_for_disconnect()

              asyncio.run(main())
            ''}
          '';
          serviceConfig = {
            Type = "exec";
            User = "fleet-notify-test";
            RuntimeDirectory = "fleet-test-notifications";
            RuntimeDirectoryMode = "0700";
            RuntimeDirectoryPreserve = "yes";
          };
        };
        fleet-test-credentials = {
          requiredBy = ["fleet-hub.service" "fleet-llm-proxy.service"];
          before = ["fleet-hub.service" "fleet-llm-proxy.service"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          path = [pkgs.openssh pkgs.jq pkgs.openssl];
          script = ''
            install -d -m 0755 /run/fleet-fixture
            umask 077
            openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out /run/fleet-fixture/vertex.pem
            jq -n --rawfile pem /run/fleet-fixture/vertex.pem \
              '{type:"service_account",project_id:"fixture-project",client_email:"not-real@example.invalid",private_key:$pem}' \
              > /run/fleet-fixture/vertex.json
            rm /run/fleet-fixture/vertex.pem
            ssh-keygen -q -t ed25519 -N "" -f /run/fleet-fixture/worker
            { printf '127.0.0.1 '; cat /run/fleet-fixture/worker.pub; } > /run/fleet-fixture/known_hosts
            chmod 0644 /run/fleet-fixture/known_hosts
          '';
        };
        "microvm@fleet-test" = {
          wantedBy = ["multi-user.target"];
          wants = ["fleet-test-part.service"];
          serviceConfig = {
            Type = "exec";
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            Restart = "always";
            RestartSec = "5s";
          };
          preStart = ''
            test ! -e /run/fleet-fixture/cannot-start
            # Pace each successful restart without overriding systemd's start limit.
            sleep 3
            echo started >> /run/fleet-vm-starts
          '';
          preStop = ''
            if [ -e /run/fleet-fixture/slow-stop ]; then
              touch /run/fleet-fixture/stop-entered
              while [ -e /run/fleet-fixture/slow-stop ]; do sleep 0.1; done
            fi
          '';
        };
        fleet-test-part = {
          partOf = ["microvm@fleet-test.service"];
          # Share the VM's startup pacing instead of racing ahead of it.
          after = ["microvm@fleet-test.service"];
          preStart = "echo started >> /run/fleet-part-starts";
          serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
        fleet-conflict-blocker = {
          after = ["microvm@fleet-test.service"];
          serviceConfig = {
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            TimeoutStopSec = "120s";
          };
          preStop = ''
            touch /run/fleet-fixture/conflict-entered
            while [ ! -e /run/fleet-fixture/conflict-release ]; do sleep 0.1; done
          '';
        };
        fleet-job-running = {
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            TimeoutStartSec = "120s";
          };
          script = ''
            touch /run/fleet-fixture/job-entered
            while [ ! -e /run/fleet-fixture/job-release ]; do sleep 0.1; done
          '';
        };
        fleet-job-waiting = {
          requires = ["fleet-job-running.service"];
          after = ["fleet-job-running.service"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = "touch /run/fleet-fixture/job-finished";
        };
        "microvm@other" = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            Type = "exec";
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
          };
        };
      };
    };
    testScript = ''
      import json
      import shlex
      import time

      unit = 'microvm@fleet-test.service'
      other = 'microvm@other.service'
      hub = 'fleet-hub.service'
      helper = 'fleet-test-part.service'
      trigger_socket = 'fleet-vm-restart.socket'
      direct_instance = 'fleet-vm-restart@x.service'
      recycler = 'fleet-recycler.service'
      journal = f'journalctl --no-pager -o cat -u {recycler}'
      notify = 'fleet-recycler-notify.service'
      receiver = 'fleet-test-notification-receiver.service'
      notify_user = 'runuser -u fleet-notify-test --'
      notify_journal = f'journalctl --no-pager -o cat -u {notify}'
      receiver_owner = (f'{notify_user} busctl --address=unix:path=/run/user/1002/bus call org.freedesktop.DBus '
                        '/org/freedesktop/DBus org.freedesktop.DBus NameHasOwner s org.freedesktop.Notifications')
      client = '${pi.packages.${system}.bun}/bin/bun ${client}'
      operator = 'runuser -u operator --'
      fleet_operator = 'runuser -u fleet-operator --'
      no_claim = f'{fleet_operator} {client} claim | grep -Fx ' + shlex.quote('{"reply":null}')
      hub_ready = f'{fleet_operator} {client} claim | grep -Fq ' + shlex.quote('"reply":')
      # Match the deployed service's supplementary group without broadening
      # the module's account configuration.
      recycler_peer = ('setpriv --reuid=fleet-recycler --regid=fleet-recycler '
                       '--groups="$(getent group fleet-hub | cut -d: -f3)" --')
      recycle_user = 'runuser -u fleet-recycler --'
      ctl = 'systemctl --no-ask-password --no-pager'
      socket_client = '${pkgs.python3}/bin/python3 ${socketClient}'
      fixture_dir = '/run/fleet-fixture'
      hold = f'{fixture_dir}/slow-stop'
      entered = f'{fixture_dir}/stop-entered'

      manager = 'busctl --allow-interactive-authorization=no call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager'
      login = 'busctl --allow-interactive-authorization=no call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager'

      def query(args, user=operator):
          return json.loads(host.succeed(f'{user} {client} {args}'))

      def prop(target, name):
          return host.succeed(f'{ctl} show -p {name} --value {target}').strip()

      def state(*targets):
          return host.succeed(f'{ctl} show -p ActiveState -p InvocationID ' + shlex.join(targets)).strip()

      def recycle_outages():
          return [line for line in host.succeed(f'journalctl --no-pager -o cat -u {hub}').splitlines()
                  if line.startswith('hub: event=recycle_outage ')]

      def notifications():
          return [json.loads(line) for line in host.succeed('cat /run/fleet-test-notifications/notify.jsonl').splitlines()]

      def sample_recycle(before, generation):
          # Sample inside the guest, without a driver round trip between reads.
          samples = f'{fixture_dir}/vm-state-samples'
          done = f'{samples}.done'
          show = f'{ctl} show --all -p ActiveState -p Job {unit}'
          sampler = (
              f'while test ! -e {done}; do {show}; echo ---; done; '
              f'{show}; echo ---; touch {samples}.complete'
          )
          host.succeed(f'timeout 240 sh -ec {shlex.quote(sampler)} '
                       f'</dev/null >{samples} 2>{samples}.err &')
          try:
              wait(host.wait_until_succeeds, f'grep -qx -- --- {samples}', timeout=30)
              hold_stop()
              try:
                  dispatch(f'automatic-{generation}')
                  wait_for_stop()
                  response = query('dispatch while-stopping')
                  assert response == {'error': 'WORKER_UNREACHABLE', 'retryable': True}, response
                  assert prop(unit, 'ActiveState') == 'deactivating'
              finally:
                  release_stop()
              recycled(before, generation)
          finally:
              host.succeed(f'touch {done}')
          # The last read occurs after recycle confirmation, before this marker.
          wait(host.wait_until_succeeds, f'test -e {samples}.complete', timeout=30)
          host.succeed(f'test ! -s {samples}.err')
          records = []
          blocks = host.succeed(f'cat {samples}').split('---\n')
          assert blocks.pop() == ""
          for block in blocks:
              fields = dict(line.split('=', 1) for line in block.splitlines() if line)
              assert fields.keys() == {'ActiveState', 'Job'}, fields
              records.append((fields['ActiveState'], fields['Job']))
          transitions = [record for i, record in enumerate(records) if i == 0 or record != records[i - 1]]
          print(f'VM ActiveState/Job: {len(records)} samples, {transitions}')
          assert records[0] == records[-1] == ('active', ""), transitions
          phases = [state for state, _ in transitions]
          assert 'deactivating' in phases and 'activating' in phases, transitions
          assert phases.index('deactivating') < phases.index('activating'), transitions
          assert all(state not in ('inactive', 'failed') or job for state, job in records), transitions
          assert recycle_outages() == []

      def pending(task):
          response = query('claim', fleet_operator)
          assert 'reply' in response, response
          claim = response['reply']
          assert claim is not None and claim['taskId'] == task, claim
          return claim['generation']

      def dispatch(task):
          response = query(f'dispatch {task}')
          assert 'reply' in response, response
          result = response['reply']
          assert (result['taskId'], result['state'], result['error']['code']) == (task, 'failed', 'WORKER_UNREACHABLE'), result

      def diagnose():
          # Printed only on failure: the build log otherwise lacks the journal.
          for command in (
              f"journalctl --no-pager -o short-monotonic -u {recycler} -u {hub} -u {unit} -u {helper} -u 'fleet-vm-restart*' | tail -n 80",
              f"{ctl} show -p Id -p ActiveState -p SubState -p Result -p NRestarts -p Job {recycler} {unit} {helper} {trigger_socket}",
              f"{fleet_operator} {client} claim",
          ):
              for line in host.execute(command + " 2>&1")[1].splitlines():
                  print(f"DIAG {line}")

      def wait(check, *args, **kwargs):
          try:
              return check(*args, **kwargs)
          except Exception:
              try:
                  diagnose()
              except Exception as error:
                  print(f"DIAG collection failed: {type(error).__name__}")
              raise

      def recycled(before, generation):
          wait(host.wait_until_succeeds, no_claim, timeout=150)
          wait(host.wait_for_unit, unit, timeout=60)
          after = prop(unit, 'InvocationID')
          assert after and after != '0' * 32 and after != before, (before, after)
          wait(host.wait_until_succeeds, f"{journal} | grep -E 'generation={generation} .*result=recycled$'", timeout=30)

      def denied(command):
          targets = (unit, other, hub, recycler, helper, trigger_socket, direct_instance)
          before = state(*targets)
          code, output = host.execute(command + " 2>&1")
          after = state(*targets)
          assert before == after, (command, before, after)
          assert code != 0, (command, output)
          assert any(reason in output.lower() for reason in ('access denied', 'authentication is required', 'permission denied', 'not authorized')), (command, output)

      def socket_request(mode='request', user='fleet-recycler'):
          return host.succeed(f'runuser -u {user} -- {socket_client} {mode}').strip()

      def hold_stop():
          host.succeed(f'rm -f {entered}; touch {hold}')

      def wait_for_stop():
          wait(host.wait_until_succeeds, f'test -e {entered}', timeout=60)
          assert prop(unit, 'ActiveState') == 'deactivating'

      def release_stop():
          host.succeed(f'rm {hold}')

      def socket_idle():
          wait(host.wait_until_succeeds, f'test "$({ctl} show -p NConnections --value {trigger_socket})" = 0', timeout=60)

      def starts():
          return int(host.succeed('wc -l < /run/fleet-vm-starts'))

      def queued_jobs(*names):
          if not names:
              names = ('fleet-job-running.service', 'fleet-job-waiting.service')
          rows = host.succeed(f'{ctl} list-jobs --no-legend').splitlines()
          return {parts[1]: (int(parts[0]), parts[2], parts[3]) for row in rows
                  if len(parts := row.split()) >= 4 and parts[1] in names}

      with subtest('boot: real hardened Fleet services'):
          wait(host.wait_for_unit, 'fleet-llm-proxy.service', timeout=120)
          wait(host.wait_for_unit, hub, timeout=120)
          wait(host.wait_for_unit, recycler, timeout=120)
          wait(host.wait_for_unit, unit)
          wait(host.wait_for_unit, other)
          wait(host.wait_until_succeeds, 'test -S /run/fleet-llm-proxy/proxy.sock', timeout=60)
          wait(host.wait_until_succeeds, no_claim, timeout=60)

      with subtest('route_dispatch refusals leave no worker claim'):
          for args, error in (
              ('route win32 proj:auto-route', 'UNSUPPORTED_PLATFORM'),
              ('route linux proj:fleet-vm-test', 'UNAUTHORIZED'),
          ):
              response = query(args)
              assert response == {'error': error, 'retryable': False}, response
              host.succeed(no_claim)

      with subtest('restart helper runs with bounded execution and a restricted sandbox'):
          for name, expected in (
              ('TimeoutStartUSec', '5min 20s'), ('TimeoutStopUSec', '5s'),
              ('PrivateNetwork', 'yes'), ('NoNewPrivileges', 'yes'),
              ('ProtectSystem', 'strict'), ('CapabilityBoundingSet', ""),
              ('UnsetEnvironment', 'REMOTE_ADDR'),
          ):
              actual = prop(direct_instance, name)
              assert actual == expected, (name, expected, actual)
          for name in ('TasksMax', 'MemoryMax'):
              actual = prop(direct_instance, name)
              assert actual.isdecimal() and 0 < int(actual) < 2**64 - 1, (name, actual)

      with subtest('manager writes denied even with a competing polkit grant'):
          denied(f'{recycle_user} {ctl} try-restart {unit}')
          for mode in ('replace', 'fail', 'flush', 'isolate', 'ignore-dependencies'):
              denied(f'{recycle_user} {manager} TryRestartUnit ss {unit} {mode}')
          denied(f'{recycle_user} {ctl} start {direct_instance}')
          denied(f'runuser -u outsider -- {ctl} try-restart {unit}')
          for verb in ('restart', 'stop', 'start', 'reload-or-restart', 'kill',
                       'set-property', 'mask', 'enable'):
              extra = ' CPUWeight=11' if verb == 'set-property' else ""
              denied(f'{recycle_user} {ctl} {verb} {unit}{extra}')
          for target in (other, hub):
              denied(f'{recycle_user} {ctl} try-restart {target}')
              denied(f'{recycle_user} {manager} TryRestartUnit ss {target} replace')
          denied(f'{recycle_user} {ctl} daemon-reload')
          denied(f'{recycle_user} systemd-run --no-ask-password --unit=fleet-forbidden.service ${pkgs.coreutils}/bin/true')
          assert prop('fleet-forbidden.service', 'LoadState') == 'not-found'
          for method in ('StartUnit', 'StopUnit', 'RestartUnit', 'ReloadOrRestartUnit'):
              denied(f'{recycle_user} {manager} {method} ss {unit} replace')
          denied(f'{recycle_user} {manager} KillUnit ssi {unit} all 15')
          for verb in ('start', 'stop', 'restart', 'try-restart'):
              target = other if verb == 'try-restart' else unit
              denied(f'{recycle_user} {manager} EnqueueUnitJob sss {target} {verb} replace')
          # These are logind's authorization-only queries. Never submit an
          # actual reboot/power-off request, even on a broken policy.
          for method in ('CanPowerOff', 'CanReboot'):
              before = state(unit)
              assert host.succeed(f'{recycle_user} {login} {method}').strip() == 's "no"'
              assert state(unit) == before

      with subtest('private socket refuses other users and protects the pathname'):
          before = state(unit, helper, other)
          for user in ('fleet-hub', 'operator', 'fleet-operator', 'outsider'):
              socket_request('denied', user)
          inode = host.succeed('stat -c "%d:%i" /run/fleet-vm-restart.sock')
          socket_request('tamper')
          assert host.succeed('stat -c "%d:%i" /run/fleet-vm-restart.sock') == inode
          assert state(unit, helper, other) == before
          count = starts()
          assert socket_request() == '6f6b0a'
          assert starts() == count + 1
          socket_idle()

      with subtest('junk bytes restart only the target and PartOf helper; queued jobs survive'):
          host.succeed(f'{ctl} start --no-block fleet-job-waiting.service')
          wait(host.wait_until_succeeds, f'test -e {fixture_dir}/job-entered', timeout=60)
          try:
              jobs = queued_jobs()
              assert {key: value[1:] for key, value in jobs.items()} == {
                  'fleet-job-running.service': ('start', 'running'),
                  'fleet-job-waiting.service': ('start', 'waiting'),
              }, jobs
              other_before = prop(other, 'InvocationID')
              count = starts()
              part_count = int(host.succeed('wc -l < /run/fleet-part-starts'))
              before = {target: prop(target, 'InvocationID') for target in (unit, helper)}
              socket_request('junk')
              for target, invocation in before.items():
                  # try-restart can finish before the PartOf restart completes.
                  wait(
                      host.wait_until_succeeds,
                      f'id=$({ctl} show -p InvocationID --value {target}); '
                      f'test -n "$id" && test "$id" != {"0" * 32} && test "$id" != {shlex.quote(invocation)}',
                      timeout=30,
                  )
                  wait(host.wait_for_unit, target, timeout=30)
                  assert prop(target, 'InvocationID') != invocation, target
              socket_idle()
              assert starts() == count + 1
              assert int(host.succeed('wc -l < /run/fleet-part-starts')) == part_count + 1
              assert queued_jobs() == jobs
              assert prop(other, 'InvocationID') == other_before
          finally:
              host.succeed(f'touch {fixture_dir}/job-release')
          for target in jobs:
              wait(host.wait_for_unit, target, timeout=30)
          host.succeed(f'test -e {fixture_dir}/job-finished')
          assert not queued_jobs()
          socket_idle()

      with subtest('a queued conflicting stop survives a restart request'):
          blocker = 'fleet-conflict-blocker.service'
          host.succeed(f'{ctl} start {blocker}')
          host.succeed(f'{ctl} stop --no-block {blocker}')
          wait(host.wait_until_succeeds, f'test -e {fixture_dir}/conflict-entered', timeout=60)
          stop_job = None
          try:
              # Inverse stop ordering holds the stop job in waiting while the
              # target is still active, so try-restart is not a no-op.
              host.succeed(f'{ctl} stop --no-block {unit}')
              jobs = queued_jobs(unit, blocker)
              assert jobs[unit][1:] == ('stop', 'waiting'), jobs
              assert jobs[blocker][1:] == ('stop', 'running'), jobs
              stop_job = jobs[unit][0]
              before = state(unit)
              assert prop(unit, 'ActiveState') == 'active'
              code, response = host.execute(f'{recycle_user} {socket_client} request')
              after = queued_jobs(unit, blocker)
              assert after == jobs, (jobs, after)
              assert (code, response.strip()) == (0, ""), (code, response)
              assert state(unit) == before
          finally:
              if stop_job is not None and queued_jobs(unit).get(unit, (None,))[0] == stop_job:
                  host.succeed(f'{ctl} cancel {stop_job}')
              host.succeed(f'touch {fixture_dir}/conflict-release; {ctl} stop {blocker}')
          socket_idle()

      with subtest('one held trigger, empty overlap response, and early disconnect'):
          count = starts()
          hold_stop()
          try:
              host.succeed(f'{recycle_user} {socket_client} request </dev/null > {fixture_dir}/held-reply 2> {fixture_dir}/held-error &')
              wait_for_stop()
              assert socket_request() == ""
              assert starts() == count
          finally:
              release_stop()
          wait(host.wait_until_succeeds, f'grep -Fxq 6f6b0a {fixture_dir}/held-reply', timeout=60)
          socket_idle()
          wait(host.wait_for_unit, unit, timeout=60)
          assert starts() == count + 1

          count = starts()
          hold_stop()
          try:
              socket_request('disconnect')
              wait_for_stop()
              assert starts() == count
          finally:
              release_stop()
          wait(host.wait_for_unit, unit, timeout=60)
          socket_idle()
          assert starts() == count + 1

      with subtest('two automatic recycles; hub cannot restart'):
          assert prop(recycler, 'ActiveState') == 'active', host.succeed(journal)
          denied(f'runuser -u fleet-hub -- {ctl} try-restart {unit}')
          for generation in (1, 2):
              before = prop(unit, 'InvocationID')
              if generation == 1:
                  sample_recycle(before, generation)
              else:
                  # Without an SSH server, this proves selection, claim and recycle, not worker execution.
                  task = f'automatic-{generation}'
                  response = query(f'route linux proj:auto-route {task}')
                  result = response['reply']
                  assert (result['taskId'], result['state'], result['error']['code']) == (task, 'failed', 'WORKER_UNREACHABLE'), result
                  status = query(f'status {task}')['reply']
                  assert (status['workerId'], status['projectScope']) == ('fleet-linux', 'proj:auto-route'), status
                  recycled(before, generation)
          assert recycle_outages() == []
          for daemon in (hub, recycler, 'fleet-llm-proxy.service'):
              assert prop(daemon, 'NRestarts') == '0', daemon

      with subtest('socket flood recovers for the next automatic recycle without reset-failed'):
          count = starts()
          hold_stop()
          try:
              socket_request('disconnect')
              wait_for_stop()
              socket_request('flood')
          finally:
              release_stop()
          wait(host.wait_for_unit, unit, timeout=60)
          # Check the kernel queue first; NConnections alone can be zero
          # between systemd accept batches even if requests are still queued.
          queue_empty = """ss -H -xln src /run/fleet-vm-restart.sock | awk '$2 == "LISTEN" && $3 == 0 { found = 1 } END { exit !found }'"""
          wait(host.wait_until_succeeds, queue_empty, timeout=60)
          socket_idle()
          restarted = starts() - count
          # After the flood the held request occupies MaxConnections=1;
          # Linux AF_UNIX queues up to Backlog+1=5. systemd closes overlapping
          # connections, and each remaining queued connection can start at most one VM.
          assert 1 <= restarted <= 6, f'flood caused {restarted} starts (1 held + at most 5 queued)'
          before = prop(unit, 'InvocationID')
          dispatch('after-flood')
          recycled(before, 3)
          assert prop(recycler, 'NRestarts') == '0'

      with subtest('control-socket roles; stopped unit stays stopped'):
          assert int(host.succeed('id -u -- operator')) == 1000
          assert int(host.succeed('id -u -- fleet-operator')) >= 1
          assert host.succeed('id -gn -- fleet-operator').strip() == 'fleet-hub'
          account = host.succeed('getent passwd fleet-operator').strip().split(':')
          assert account[-1].endswith('/nologin'), account[-1]
          host.succeed(f'{ctl} stop {unit}')
          before = state(unit)
          assert socket_request() == '6f6b0a'
          assert state(unit) == before
          dispatch('initially-stopped')
          generation = pending('initially-stopped')
          assert query('claim', operator)['error'] == 'UNAUTHORIZED'
          assert query(f'confirm {generation}', operator)['error'] == 'UNAUTHORIZED'
          assert query(f'confirm {generation}', fleet_operator)['error'] == 'UNAUTHORIZED'
          # recycle_pending remains recycler-only, unlike worker_claim_status.
          assert query('pending', fleet_operator)['error'] == 'UNAUTHORIZED'
          assert query('dispatch from-recycler', recycler_peer)['error'] == 'UNAUTHORIZED'
          assert query('pending', recycler_peer) == {'reply': {'workerId': 'fleet-linux', 'generation': generation}}
          # The service has observed this exact pending claim while stopped.
          wait(host.wait_until_succeeds, f"{journal} | grep -F 'generation={generation} unit is inactive; waiting'", timeout=60)
          assert state(unit) == before
          assert pending('initially-stopped') == generation
          denied(f'{recycle_user} {ctl} start {unit}')
          denied(f'{recycle_user} {manager} StartUnit ss {unit} replace')
          host.succeed(f'{ctl} start {unit}')
          # Starting the VM manually is not confirmation; the recycler must
          # still use try-restart (journal checks generation and result).
          wait(host.wait_until_succeeds, no_claim, timeout=150)
          wait(host.wait_until_succeeds, f"{journal} | grep -E 'generation={generation} .*result=recycled$'", timeout=30)
          wait(host.wait_for_unit, unit)

      with subtest('notification receiver and home isolation probes are ready'):
          assert notify in prop(recycler, 'OnFailure').split()
          assert prop(notify, 'LoadState') == 'loaded'
          assert prop(notify, 'Type') == 'oneshot'
          assert prop(notify, 'User') == 'fleet-notify-test'
          host.succeed('loginctl show-user -p Linger --value fleet-notify-test | grep -Fx yes')
          wait(host.wait_until_succeeds, 'test -S /run/user/1002/bus', timeout=60)
          host.succeed(f'{ctl} start {receiver}')
          wait(host.wait_until_succeeds, f"{receiver_owner} | grep -Fx 'b true'", timeout=60)
          assert notifications() == []
          # Both files are readable outside the unit, including the other user's
          # deliberately public marker, so normal UNIX permissions cannot pass this probe.
          host.succeed('install -o fleet-notify-test -m 0600 /dev/null /home/fleet-notify-test/sandbox-marker')
          host.succeed('install -o outsider -m 0644 /dev/null /home/outsider/sandbox-marker')
          host.succeed(f'{notify_user} ${pkgs.coreutils}/bin/cat /home/fleet-notify-test/sandbox-marker /home/outsider/sandbox-marker')
          dropin = f'/run/systemd/system/{notify}.d'
          probe = '[Service]\nExecStartPost=${pkgs.writeShellScript "fleet-test-notify-sandbox" ''
        set -eu
        test "$(${pkgs.coreutils}/bin/id -u)" = 1002
        if ${pkgs.coreutils}/bin/cat /home/fleet-notify-test/sandbox-marker >/dev/null 2>&1; then
          echo "notify service can read its user's home" >&2
          exit 1
        fi
        if ${pkgs.coreutils}/bin/cat /home/outsider/sandbox-marker >/dev/null 2>&1; then
          echo "notify service can read another user's home" >&2
          exit 1
        fi
        echo "fleet-notify sandbox probe passed"
      ''}\n'
          host.succeed(f"mkdir -p {dropin}; printf '%s' {shlex.quote(probe)} > {dropin}/test-probe.conf")
          host.succeed(f'{ctl} daemon-reload')

      with subtest('missing restart socket retains claim and manual service restart recovers'):
          before = state(unit)
          host.succeed(f'{ctl} stop {trigger_socket}')
          host.succeed('test ! -S /run/fleet-vm-restart.sock')
          dispatch('missing-socket')
          generation = pending('missing-socket')
          wait(host.wait_until_succeeds, f'{ctl} is-failed --quiet {recycler}', timeout=120)
          assert prop(recycler, 'ExecMainStatus') == '70'
          assert pending('missing-socket') == generation
          assert state(unit) == before
          wait(host.wait_until_succeeds,
               f"{notify_journal} | grep -Fx 'fleet-notify sandbox probe passed'", timeout=60)
          wait(host.wait_until_succeeds,
               f'test "$({ctl} show -p Job --value {notify})" = ""', timeout=30)
          assert prop(notify, 'Result') == 'success'
          delivered = notifications()
          assert len(delivered) == 1, delivered
          message = delivered[0]
          assert message['summary'] == 'Fleet recycler failed', message
          assert message['urgency'] == ['y', 2], message
          assert 'fleet-linux' in message['body'] and 'journalctl -u fleet-recycler' in message['body'], message
          before_invocation = prop(unit, 'InvocationID')
          host.succeed(f'{ctl} start {trigger_socket} && {ctl} restart {recycler}')
          recycled(before_invocation, generation)

      with subtest('real recycler sandbox and hub lifecycles are independent'):
          assert prop(recycler, 'User') == 'fleet-recycler'
          assert prop(recycler, 'PrivateNetwork') == 'yes'
          assert prop(recycler, 'RestrictAddressFamilies') == 'AF_UNIX'
          # systemctl show renders this a(ss) as [unprintable], even empty.
          credentials = host.succeed('busctl get-property org.freedesktop.systemd1 '
                                     '/org/freedesktop/systemd1/unit/fleet_2drecycler_2eservice '
                                     'org.freedesktop.systemd1.Service LoadCredential')
          assert credentials.strip() == 'a(ss) 0', 'recycler must not load credentials'
          pid = int(prop(recycler, 'MainPID'))
          assert pid > 1
          enter = f'nsenter --target {pid} --mount -- {recycle_user}'
          wait(host.wait_for_unit, 'systemd-resolved.service', timeout=60)
          for directory, positive in (
              ('/run/systemd/resolve', 'test -d /run/systemd/resolve'),
              ('/nix/var/nix/daemon-socket', 'test -S /nix/var/nix/daemon-socket/socket'),
          ):
              host.succeed(f'{recycle_user} {positive} && {recycle_user} test -x {directory}')
              host.succeed(f'{enter} test -x /run')
              host.fail(f'{enter} test -x {directory}')
          before_hub = prop(hub, 'InvocationID')
          host.succeed(f'{ctl} restart {recycler}')
          assert prop(hub, 'InvocationID') == before_hub
          host.succeed(f'{ctl} stop {hub} && {ctl} restart {recycler}')
          wait(host.wait_for_unit, recycler, timeout=60)
          assert prop(hub, 'ActiveState') == 'inactive'
          host.succeed(f'{ctl} start {hub}')
          wait(host.wait_until_succeeds, no_claim, timeout=60)
          before_recycler = prop(recycler, 'InvocationID')
          before_hub = prop(hub, 'InvocationID')
          host.succeed(f'{ctl} restart {hub}')
          wait(host.wait_until_succeeds, hub_ready, timeout=60)
          assert prop(hub, 'InvocationID') != before_hub
          assert prop(recycler, 'InvocationID') == before_recycler
          assert prop(recycler, 'ActiveState') == 'active'

      with subtest('SIGKILL, daemon-reload and hub restart with a pending claim'):
          for task in ('killed-recycler', 'daemon-reload', 'restarted-hub'):
              before = prop(unit, 'InvocationID')
              hold_stop()
              try:
                  dispatch(task)
                  generation = pending(task)
                  wait_for_stop()
                  assert pending(task) == generation
                  if task == 'killed-recycler':
                      host.succeed(f'{ctl} kill --kill-whom=main --signal=KILL {recycler}')
                  elif task == 'daemon-reload':
                      host.succeed(f'{ctl} daemon-reload')
                  else:
                      before_hub = prop(hub, 'InvocationID')
                      before_recycler = prop(recycler, 'InvocationID')
                      host.succeed(f'{ctl} restart {hub}')
                      wait(host.wait_until_succeeds, hub_ready, timeout=60)
                      assert prop(hub, 'InvocationID') != before_hub
                      assert prop(recycler, 'InvocationID') == before_recycler
                  assert pending(task) == generation
              finally:
                  release_stop()
              recycled(before, generation)
              assert prop(recycler, 'NRestarts') == '1'
              if task == 'killed-recycler':
                  after_kill = notifications()
                  print(f'Notify calls before/after recycler automatic restart: {len(delivered)}/{len(after_kill)}')
                  assert after_kill == delivered, after_kill

      with subtest('settled VM failure preserves claim and does not restart recycler'):
          assert notifications() == delivered
          host.succeed(f'{ctl} stop {receiver}')
          assert host.succeed(receiver_owner).strip() == 'b false'
          # Keep production Restart=always/RestartSec=5s. Cap starts for this
          # case so a second start hits the limit and settles as failed instead
          # of waiting out the 660-second unsettled-unit deadline per attempt.
          dropin = f'/run/systemd/system/{unit}.d'
          host.succeed(f"mkdir -p {dropin}; printf '[Unit]\nStartLimitIntervalSec=1h\nStartLimitBurst=1\n' > {dropin}/test-limit.conf")
          host.succeed(f'{ctl} daemon-reload && {ctl} reset-failed {unit}')
          before = prop(recycler, 'InvocationID')
          restarts = prop(recycler, 'NRestarts')
          host.succeed('touch /run/fleet-fixture/cannot-start')
          dispatch('broken-vm')
          generation = pending('broken-vm')
          wait(host.wait_until_succeeds, f'test "$({ctl} show -p ExecMainStatus --value {recycler})" = 70', timeout=120)
          # Allow more than RestartSec=5s to elapse; a transient failed state
          # alone would pass when RestartPreventExitStatus is removed.
          time.sleep(8)
          assert prop(recycler, 'ActiveState') == 'failed'
          assert prop(recycler, 'ExecMainStatus') == '70'
          assert prop(recycler, 'InvocationID') == before
          assert prop(recycler, 'NRestarts') == restarts
          wait(host.wait_until_succeeds, f'{ctl} is-failed --quiet {notify}', timeout=60)
          notify_exit = prop(notify, 'ExecMainStatus')
          assert notify_exit.isdecimal() and int(notify_exit) > 0, notify_exit
          assert notifications() == delivered
          assert prop(recycler, 'ActiveState') == 'failed'
          assert prop(unit, 'ActiveState') == 'failed'
          assert pending('broken-vm') == generation
          claim = query('claim', fleet_operator)
          assert recycle_outages() == []
          for task in ('after-failure', 'after-failure-again'):
              response = query(f'dispatch {task}')
              assert response == {'error': 'WORKER_UNREACHABLE', 'retryable': False}, response
              assert query('claim', fleet_operator) == claim
              assert pending('broken-vm') == generation
          outages = recycle_outages()
          assert outages == ['hub: event=recycle_outage worker=fleet-linux recycler=failed vm=failed'], outages
    '';
  };
  wipe = pkgs.testers.runNixOSTest {
    name = "fleet-wipe";
    globalTimeout = 500;
    nodes = {
      working = wipeNode false;
      broken = wipeNode true;
    };
    testScript = ''
      import re

      with subtest('wipe: working disks lose their sentinels across reboot'):
          working.start(allow_reboot=True)
          working.wait_for_unit('multi-user.target', timeout=150)
          working.wait_for_unit('sshd.service', timeout=60)
          before = working.succeed('cat /proc/sys/kernel/random/boot_id').strip()
          for path in ('/var', '/work', '/wipe-overlay'):
              working.succeed(f'mountpoint -q {path} && touch {path}/wipe-sentinel && test -f {path}/wipe-sentinel')
          working.succeed('sync')
          working.reboot()
          working.wait_until_succeeds(f'test "$(cat /proc/sys/kernel/random/boot_id)" != {before}', timeout=180)
          working.wait_for_unit('multi-user.target', timeout=150)
          working.wait_for_unit('sshd.service', timeout=60)
          for path in ('/var', '/work', '/wipe-overlay'):
              working.succeed(f'mountpoint -q {path} && test ! -e {path}/wipe-sentinel')
          # Positive controls: all markers used on the broken boot really
          # are emitted by this version of systemd and visible on the console.
          for marker in ('Switching root', 'Reached target Multi-User System', 'Started SSH Daemon'):
              working.wait_for_console_text(marker, timeout=60)
          working.shutdown()

      with subtest('wipe: format error prevents root mount and switch to stage 2'):
          broken.start()
          broken.wait_for_console_text('FLEET_WIPE_BLOCKED_IN_INITRD', timeout=150)
          console = broken.get_console_log()
          assert re.search(r'/dev/disk/by-id/virtio-wipe-work: (Operation not permitted|Read-only file system|Permission denied)', console), 'mkfs did not report the injected disk error'
          assert 'Switching root' not in console
          assert 'Reached target Multi-User System' not in console
          assert 'Started SSH Daemon' not in console
    '';
  };
  limits = pkgs.testers.runNixOSTest {
    name = "fleet-guest-limits";
    globalTimeout = 900;
    nodes.vm = limitsNode;
    testScript = ''
      import json

      uid = ${toString limitsUid}
      control = '${limitsDir}'
      slice_name = f'user-{uid}.slice'
      slice_path = f'/user.slice/{slice_name}'
      cgroup = f'/sys/fs/cgroup{slice_path}'
      ssh = (f'timeout 420 ssh -F /dev/null -o BatchMode=yes -o ConnectTimeout=30 '
             f'-o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null '
             f'-o UserKnownHostsFile={control}/keys/known_hosts -i {control}/keys/client agent@127.0.0.1')
      errors = []

      def verify(name, body):
          # Report independent red cases rather than stopping at the first cap.
          try:
              with subtest(name):
                  body()
          except Exception as error:
              errors.append(f'{name}: {error}')

      def invocation():
          vm.succeed('systemctl is-active --quiet sshd.service')
          value = vm.succeed('systemctl show --value -p InvocationID sshd.service').strip()
          assert value and value != '0' * 32, 'missing sshd invocation ID'
          return value

      def probe():
          info = json.loads(vm.succeed(f'{ssh} probe'))
          assert info['cgroup'].startswith(f'0::{slice_path}/session-'), info
          return info

      def start(action):
          vm.succeed(f'(if {ssh} {action} > {control}/{action}.json 2> {control}/{action}.err; '
                     f'then rc=0; else rc=$?; fi; echo "$rc" > {control}/{action}.status) '
                     '</dev/null >/dev/null 2>&1 &')
          wait_for_lines(action, 1)

      def wait_for_lines(action, count):
          vm.wait_until_succeeds(f'test "$(wc -l < {control}/{action}.json)" -ge {count} '
                                 f'|| test -e {control}/{action}.status', timeout=120)
          lines = vm.succeed(f'cat {control}/{action}.json').splitlines()
          assert len(lines) >= count, vm.succeed(f'cat {control}/{action}.err')
          return [json.loads(line) for line in lines]

      def releases(action):
          vm.succeed(f'touch {control}/{action}.release')
          vm.wait_until_succeeds(f'test -s {control}/{action}.status', timeout=90)
          assert vm.succeed(f'cat {control}/{action}.status').strip() == '0', vm.succeed(f'cat {control}/{action}.err')
          vm.wait_until_succeeds(f'if pgrep -u {uid} >/dev/null; then exit 1; else test $? -eq 1; fi', timeout=90)

      def event_counts(file):
          return {key: int(value) for key, value in
                  (line.split() for line in vm.succeed(f'cat {cgroup}/{file}').splitlines())}

      def scenario(action, check_result, events=None):
          start(action)
          try:
              ready = wait_for_lines(action, 1)[0]
              assert ready['ready'] and ready['cgroup'].startswith(f'0::{slice_path}/session-'), ready
              before = event_counts(events) if events else {}
              vm.succeed(f'touch {control}/{action}.go')
              result = wait_for_lines(action, 2)[1]
              after = event_counts(events) if events else {}
              assert probe()['cgroup'] != ready['cgroup'], 'probe reused the scenario SSH session'
              assert invocation() == sshd, 'sshd restarted during the scenario'
              vm.succeed(f'test ! -e {control}/{action}.status')
              check_result(result, before, after)
          finally:
              releases(action)

      def check_bun():
          bun = probe()['bun']
          assert bun is not None, 'Bun is absent from the forced-command PATH'
          assert vm.succeed(f'readlink -f -- {bun}').strip() == vm.succeed('readlink -f -- ${pi.packages.${system}.bun}/bin/bun').strip()

      def check_pids(result, before, after):
          assert result['eagain'] and 990 <= result['started'] < 1024, result
          assert after['max'] > before['max'], (before, after)
          assert vm.succeed(f'cat {cgroup}/pids.max').strip() == '1024'

      def check_memory(result, before, after):
          assert result['sigkill'], result
          assert after['oom'] > before['oom'] and after['oom_kill'] > before['oom_kill'], (before, after)
          limit = int(vm.succeed(f'cat {cgroup}/memory.max'))
          physical = int(vm.succeed("awk '/^MemTotal:/ {print $2}' /proc/meminfo")) * 1024
          assert abs(limit - physical * 3 // 4) < 1024 * 1024, (limit, physical)

      def check_home(result, before, after):
          assert result == {'total': 512 * 1024**2, 'allocated': 511 * 1024**2, 'enospc': True}, result
          assert vm.succeed('findmnt -n -o FSTYPE --mountpoint /home/agent').strip() == 'tmpfs'

      def check_detach():
          start('detach')
          try:
              pid = wait_for_lines('detach', 1)[0]['detached']
              assert vm.succeed(f'ps -o uid=,sid= -p {pid}').split() == [str(uid), str(pid)]
          finally:
              releases('detach')

      def check_daemon():
          vm.succeed('nix store info --store daemon')
          status, output = vm.execute(f'{ssh} daemon 2>&1')
          assert status == 1, (status, output)
          # Nix may reset the socket before the client can read a diagnostic.
          # Check the daemon's own reason, not the client's transport error.
          vm.succeed('journalctl --sync')
          log = vm.succeed('journalctl -b -u nix-daemon.service --no-pager -o cat')
          assert "user 'agent' is not allowed to connect to the Nix daemon" in log, log
          vm.succeed('nix store info --store daemon')

      vm.wait_for_unit('sshd.service', timeout=120)
      sshd = invocation()
      probe()
      verify('guest Bun on forced-command PATH', check_bun)
      verify('bounded fork flood hits agent slice task limit', lambda: scenario('pids', check_pids, 'pids.events'))
      verify('bounded allocation is killed by agent slice OOM', lambda: scenario('memory', check_memory, 'memory.events'))
      verify('home tmpfs fills at 512 MiB', lambda: scenario('home', check_home))
      verify('SSH exit kills all agent processes including setsid child', check_detach)
      verify('Nix daemon accepts root and denies the SSH agent', check_daemon)
      assert not errors, '\n'.join(errors)
    '';
  };
}
