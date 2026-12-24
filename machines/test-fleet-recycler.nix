# From the repository root (KVM, both tests):
#   FLEET_PI_CONFIG=/path/to/pi-config nix build --impure -f machines/test-fleet-recycler.nix recycler wipe
# Without KVM, build the driver and run it outside the sandbox (repeat with wipe.driver):
#   FLEET_PI_CONFIG=/path/to/pi-config nix build --impure -f machines/test-fleet-recycler.nix recycler.driver -o /tmp/fleet-recycler-driver
#   (cd "$(mktemp -d)" && XDG_RUNTIME_DIR="$PWD" /tmp/fleet-recycler-driver/bin/nixos-test-driver)
# Omit FLEET_PI_CONFIG to use the lock. The flake runs both tests as checks on a KVM host:
#   nix build .#checks.x86_64-linux.fleet-recycler .#checks.x86_64-linux.fleet-recycler-wipe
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
    import { dispatchFleetTask, getWorkerClaimStatus, getPendingRecycle, confirmWorkerRecycled } from
      '${runtime}/share/pi-config/agent/extensions/fleet-client/client.ts';
    import { FleetProtocolError } from
      '${runtime}/share/pi-config/agent/lib/fleet-protocol/index.ts';
    const [op, arg] = process.argv.slice(2);
    const socket = '/run/fleet-hub/control.sock';
    const workerId = 'fleet-linux';
    const launchModel = 'anthropic-vertex/claude-sonnet-5-5';
    try {
      let reply;
      switch (op) {
        case 'dispatch': reply = await dispatchFleetTask(socket, {
          taskId: arg, workerId, launchModel, allowedModels: [launchModel],
          projectScope: 'proj:fleet-vm-test', templateId: 'readonly-audit',
          leaseMs: 30000, tokenBudget: { maxInput: 4096, maxOutput: 512 }, untrustedData: [],
        }); break;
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

    path = "/run/fleet-vm-restart.sock"
    mode = sys.argv[1]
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
  guest =
    (lib.evalModules {
      specialArgs.inputs = {};
      modules = [
        ../machines/sandboxvm/fleet-nixos-guest.nix
        {
          options = {
            sandboxvm = lib.mkOption {type = lib.types.attrs;};
            microvm.vms = lib.mkOption {type = lib.types.lazyAttrsOf lib.types.raw;};
            assertions = lib.mkOption {type = lib.types.listOf lib.types.raw;};
          };
          config.sandboxvm.vms.wipe = {
            os = "fleet-nixos";
            id = "wipe";
          };
        }
      ];
    }).config.microvm.vms.wipe.config {
      inherit lib pkgs;
      utils = guestUtils;
      config.microvm.writableStoreOverlay = "/wipe-overlay";
    };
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
in {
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
        sshKeyFiles.worker = "/run/fleet-fixture/worker";
        workersJson = pkgs.writeText "test-fleet-workers.json" (builtins.toJSON [
          {
            workerId = "fleet-linux";
            agentRole = "worker";
            isolationProfile = "shareless-vm";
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
      };
      systemd.services = {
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
      client = '${pi.packages.${system}.bun}/bin/bun ${client}'
      operator = 'runuser -u operator --'
      fleet_operator = 'runuser -u fleet-operator --'
      no_claim = f'{fleet_operator} {client} claim | grep -Fx ' + shlex.quote('{"reply":null}')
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

      def pending(task):
          claim = query('claim', fleet_operator)['reply']
          assert claim is not None and claim['taskId'] == task, claim
          return claim['generation']

      def dispatch(task):
          response = query(f'dispatch {task}')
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
              dispatch(f'automatic-{generation}')
              recycled(before, generation)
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
                      assert prop(hub, 'InvocationID') != before_hub
                      assert prop(recycler, 'InvocationID') == before_recycler
                  assert pending(task) == generation
              finally:
                  release_stop()
              recycled(before, generation)
              assert prop(recycler, 'NRestarts') == '1'

      with subtest('settled VM failure preserves claim and does not restart recycler'):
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
          assert prop(unit, 'ActiveState') == 'failed'
          assert pending('broken-vm') == generation
          assert query('dispatch after-failure') == {'error': 'WORKER_UNREACHABLE', 'retryable': True}
          assert pending('broken-vm') == generation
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
}
