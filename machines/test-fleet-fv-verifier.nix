# Real systemd and nested KVM; requires a KVM builder exposing vmx or svm.
{
  pkgs,
  nixpkgsSource,
  piConfig,
}: let
  system = pkgs.stdenv.hostPlatform.system;
  packages = piConfig.packages.${system};
  guest = import ./sandboxvm/fleet-lean-verifier-guest.nix {
    inherit pkgs piConfig;
    enableKvm = true;
  };
  unit = "dispatch-admission";
  assets = guest.units.${unit};
  socketPath = "/run/fleet-fv-verifier/helper.sock";
  workRoot = "/var/lib/fleet-fv-verifier/work";
  bunfig = pkgs.writeText "fleet-fv-test-bunfig.toml" "";
  client = pkgs.writeText "fleet-fv-vm-client.ts" ''
    import assert from 'node:assert/strict';
    import { createHash } from 'node:crypto';
    import { readdirSync, readFileSync } from 'node:fs';
    import { createConnection } from 'node:net';
    import {
      canonicalFvManifestDigestHex, createUnixSocketFvVerifierClient,
      decodeFvVerdictFrame, encodeFvRequestFrame,
    } from '${piConfig}/fleet/hub/fv-verdict.ts';

    const socketPath = '${socketPath}';
    const unit = '${unit}';
    const assets = '${assets}';
    const [scenario] = process.argv.slice(2);
    assert.ok(['unauthorized', 'honest', 'cheating', 'stale-manifest', 'open-control', 'verdict-disk'].includes(scenario));
    const sha256 = (body: string | Uint8Array) => createHash('sha256').update(body).digest('hex');

    function solutionFiles(root: string, prefix = 'solution/') {
      const files: { path: string; content: Buffer }[] = [];
      for (const entry of readdirSync(root, { withFileTypes: true })) {
        const absolutePath = root + '/' + entry.name;
        const relativePath = prefix + entry.name;
        if (entry.isDirectory()) {
          files.push(...solutionFiles(absolutePath, relativePath + '/'));
        } else {
          assert.ok(entry.isFile(), 'solution fixture is not a regular file');
          files.push({ path: relativePath, content: readFileSync(absolutePath) });
        }
      }
      return files.sort((a, b) => a.path < b.path ? -1 : a.path > b.path ? 1 : 0);
    }

    const files = solutionFiles(assets + (scenario === 'cheating' ? '/cheating-solution' : '/honest-solution'));
    assert.ok(files.length > 0);
    if (scenario === 'open-control' || scenario === 'verdict-disk') {
      const device = scenario === 'open-control' ? '/dev/null' : '/dev/vdb';
      const solution = files.find(file => file.path === 'solution/DispatchAdmissionPolicy/Solution.lean');
      assert.ok(solution, 'missing main Lean solution');
      // Only attempt a read-only open: no bytes are read or written. If the
      // open succeeds the honest proof still builds. /dev/null proves the
      // same #eval is actually valid in the guest's build environment.
      solution.content = Buffer.concat([solution.content, Buffer.from([
        "", "", '#eval do',
        '  let _ ← IO.FS.Handle.mk ' + JSON.stringify(device) + ' .read',
        '  pure ()', "",
      ].join('\n'))]);
    }

    let manifestJson = readFileSync(assets + '/manifest.json', 'utf8');
    const bakedDigest = readFileSync(assets + '/manifest.digest', 'utf8').trim();
    assert.match(bakedDigest, /^[0-9a-f]{64}$/);
    assert.equal(canonicalFvManifestDigestHex(manifestJson, unit), bakedDigest);
    let manifestDigest = bakedDigest;
    if (scenario === 'stale-manifest') {
      // Valid schema and correct request digest for these bytes, but it no
      // longer names the trusted pinned files baked into the guest.
      const manifest = JSON.parse(manifestJson);
      const pin = manifest.pinnedFiles[0];
      pin.sha256 = (pin.sha256[0] === '0' ? '1' : '0') + pin.sha256.slice(1);
      manifestJson = JSON.stringify(manifest);
      manifestDigest = canonicalFvManifestDigestHex(manifestJson, unit);
      assert.notEqual(manifestDigest, bakedDigest);
    }

    const solutionEntries = files.map(({ path, content }) => ({
      bytes: content.length,
      path: 'fv/lean/' + unit + '/' + path,
      sha256: sha256(content),
    }));
    const binding = {
      jobNonce: 'gate-e2-3-' + (scenario === 'unauthorized' ? 'honest' : scenario),
      unit,
      manifestDigest,
      solutionDigest: sha256('fleet-fv-solution/v1\n' + JSON.stringify(solutionEntries)),
      candidateDigest: sha256('gate-e2-3 candidate ' + (scenario === 'unauthorized' ? 'honest' : scenario)),
    };
    const request = { ...binding, manifestJson, files };

    if (scenario === 'unauthorized') {
      // The other UID has the socket's group, so connect must succeed. A
      // filesystem refusal, missing socket or timeout cannot prove SO_PEERCRED.
      const frame = encodeFvRequestFrame(request);
      await new Promise<void>((resolve, reject) => {
        const socket = createConnection({ path: socketPath, allowHalfOpen: true });
        let connected = false;
        const deadline = setTimeout(() => socket.destroy(new Error('unauthorized socket did not close')), 15000);
        socket.on('connect', () => {
          connected = true;
          socket.end(frame);
        });
        socket.on('data', () => socket.destroy(new Error('unauthorized peer received reply bytes')));
        socket.on('end', () => socket.destroy());
        socket.on('error', (error: NodeJS.ErrnoException) => {
          if (!connected || !['ECONNRESET', 'EPIPE'].includes(error.code ?? "")) reject(error);
        });
        socket.on('close', () => {
          clearTimeout(deadline);
          if (connected) resolve();
          else reject(new Error('unauthorized UID never connected'));
        });
      });
    } else {
      const helper = createUnixSocketFvVerifierClient({ socketPath, timeoutMs: 630000 });
      const { frame } = await helper.runJob(request);
      assert.equal(frame.byteLength, 65536);
      const verdict = decodeFvVerdictFrame(frame);
      const { jobNonce, unit, manifestDigest, solutionDigest, candidateDigest, vmIncarnation } = verdict;
      assert.deepEqual({ jobNonce, unit, manifestDigest, solutionDigest, candidateDigest }, binding);
      assert.match(vmIncarnation, /^[0-9a-f]{64}$/);
      process.stdout.write(JSON.stringify(verdict));
    }
  '';
  clientCommand = "${packages.bun}/bin/bun --no-env-file --no-install --config=${bunfig} ${client}";
in
  pkgs.testers.runNixOSTest {
    name = "fleet-fv-verifier";
    node.pkgs = pkgs.lib.mkForce (import nixpkgsSource {inherit system;});
    qemu.forceAccel = true;
    requiredFeatures.kvm = true;
    nodes.host = {
      imports = [../modules/services/fleet-fv-verifier.nix];
      virtualisation = {
        memorySize = 8192;
        cores = 4;
        qemu.options = ["-cpu" "host"];
      };
      services.fleetFvVerifier = {
        enable = true;
        package = packages.fleet-fv-supervisor;
        vmProgram = "${guest.launcher}/bin/fleet-fv-vm-launch";
        vmArgs = ["{input_dir}" "{job_binding}" "{output_block}"];
        enableKvm = true;
        allowedHubUser = "fleet-hub";
      };
      users.users.fleet-hub = {
        isSystemUser = true;
        group = "fleet-fv-verifier";
      };
      users.users.fv-untrusted = {
        isSystemUser = true;
        group = "fleet-fv-verifier";
      };
    };
    testScript = ''
      import json
      from datetime import timedelta

      def clean_workdir():
          assert host.succeed("find ${workRoot} -mindepth 1 -maxdepth 1 -print") == ""

      def submit(scenario):
          return json.loads(host.succeed(
              f"runuser -u fleet-hub -- ${clientCommand} {scenario}",
              timeout=timedelta(seconds=650),
          ))

      host.start()
      # Load the proper vendor driver even if the guest didn't autoload it.
      host.wait_for_unit("multi-user.target")
      host.succeed(
          "if grep -qw svm /proc/cpuinfo; then modprobe kvm_amd; "
          "elif grep -qw vmx /proc/cpuinfo; then modprobe kvm_intel; "
          "else echo 'nested KVM is not exposed' >&2; exit 1; fi; test -c /dev/kvm"
      )
      host.wait_for_unit("fleet-fv-verifier.service")

      with subtest("startup sweeps stale jobs before exposing the socket"):
          host.succeed("install -d -m 0700 -o fleet-fv-verifier -g fleet-fv-verifier ${workRoot}/job-stale-test")
          host.succeed("test -d ${workRoot}/job-stale-test && systemctl restart fleet-fv-verifier.service")
          host.wait_for_open_unix_socket("${socketPath}", timeout=timedelta(seconds=30))
          clean_workdir()

      with subtest("socket group grants reachability but not authorization"):
          host.succeed('test "$(id -u fleet-hub)" != "$(id -u fv-untrusted)"')
          host.succeed("runuser -u fv-untrusted -- ${clientCommand} unauthorized", timeout=timedelta(seconds=25))
          clean_workdir()

      with subtest("honest dispatch admission proof and controls in KVM"):
          verdict = submit("honest")
          assert verdict["verdict"] == "proved", verdict
          assert verdict["controls"] == {"honestPassed": True, "cheatingRejected": True}, verdict
          clean_workdir()

      with subtest("cheating dispatch admission solution is unproved"):
          verdict = submit("cheating")
          assert verdict["verdict"] == "unproved", verdict
          clean_workdir()

      with subtest("valid manifest with non-baked digest is invalid input"):
          verdict = submit("stale-manifest")
          assert (verdict["verdict"], verdict["reason"]) == ("unproved", "invalid_input"), verdict
          clean_workdir()

      with subtest("Lean build UID cannot open the verdict block device"):
          verdict = submit("open-control")
          assert verdict["verdict"] == "proved", verdict
          clean_workdir()
          verdict = submit("verdict-disk")
          assert (verdict["verdict"], verdict["reason"]) == ("unproved", "build_failed"), verdict
          clean_workdir()
    '';
  }
