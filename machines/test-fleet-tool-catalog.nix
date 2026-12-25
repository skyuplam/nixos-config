{
  pkgs,
  piConfig,
  piAgent,
}: let
  catalog = pkgs.writeText "fleet-catalog-export.ts" ''
    const { WORKSPACE_TOOLS } = await import(process.argv[2]);
    process.stdout.write(JSON.stringify(WORKSPACE_TOOLS));
  '';
  compare = pkgs.writeText "fleet-catalog-compare.mjs" ''
    import assert from 'node:assert/strict';
    import { readFileSync } from 'node:fs';
    import { pathToFileURL } from 'node:url';

    const [catalogPath, piToolsPath] = process.argv.slice(2);
    const expected = JSON.parse(readFileSync(catalogPath, 'utf8'));
    assert.ok(Array.isArray(expected) && expected.length === 7, 'expected seven catalog tools');
    assert.equal(new Set(expected.map(({name}) => name)).size, 7, 'duplicate catalog tool');

    const { createAllTools } = await import(pathToFileURL(piToolsPath).href);
    const tools = createAllTools(process.cwd());
    const actual = expected.map(({name}) => {
      assert.ok(Object.hasOwn(tools, name), 'catalog tool missing in Pi');
      const tool = tools[name];
      return {name: tool.name, description: tool.description, inputSchema: tool.parameters};
    });
    // JSON semantics, not TypeBox internals or object key serialization order.
    assert.deepEqual(JSON.parse(JSON.stringify(actual)), expected);
  '';
in
  pkgs.runCommand "fleet-tool-catalog" {
    nativeBuildInputs = [piConfig.packages.x86_64-linux.bun pkgs.nodejs_22];
    catalogSource = "${piConfig}/agent/lib/fleet-protocol/tool-catalog.ts";
    piTools = "${piAgent.packages.x86_64-linux.default}/lib/pi/node_modules/@earendil-works/pi-coding-agent/dist/core/tools/index.js";
  } ''
    export HOME="$TMPDIR" LC_ALL=C GIT_OPTIONAL_LOCKS=0
    bun ${catalog} "$catalogSource" > catalog.json
    node ${compare} catalog.json "$piTools"
    touch "$out"
  ''
