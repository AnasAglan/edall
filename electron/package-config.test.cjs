"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const pkg = require("./package.json");

test("desktop package pins Electron and electron-builder and defines a Windows installer script", () => {
  assert.equal(pkg.name, "edall-desktop");
  assert.equal(pkg.productName, "EdAll");
  assert.equal(pkg.version, "2.0.0");
  assert.equal(pkg.main, "main.cjs");
  assert.equal(pkg.devDependencies.electron, "45.5.0");
  assert.equal(pkg.devDependencies["electron-builder"], "26.18.1");
  assert.equal(pkg.scripts["build:win"], "electron-builder --win nsis --x64");
});

test("Windows installer keeps yt-dlp and Deno outside ASAR and includes the platform snapshot", () => {
  assert.equal(pkg.build.asar, true);
  assert.deepEqual(pkg.build.asarUnpack, ["bin/**"]);
  assert.ok(pkg.build.files.includes("main.cjs"));
  assert.ok(pkg.build.files.includes("preload.cjs"));
  assert.ok(pkg.build.files.includes("offline.html"));
  assert.ok(pkg.build.files.includes("offline.js"));
  assert.ok(pkg.build.files.includes("offline-library.cjs"));
  assert.ok(pkg.build.files.includes("offline-vault.cjs"));
  assert.ok(pkg.build.files.includes("safe-storage-adapter.cjs"));
  assert.ok(pkg.build.files.includes("platform/**/*"));
  assert.ok(pkg.build.files.includes("bin/**/*"));
  assert.equal(pkg.build.directories.buildResources, "assets");
  assert.equal(pkg.build.win.icon, "assets/icon.ico");
  assert.ok(pkg.build.win.target.some((target) => target.target === "nsis" && target.arch.includes("x64")));
  assert.equal(pkg.build.nsis.oneClick, false);
  assert.equal(pkg.build.nsis.perMachine, false);
  assert.equal(pkg.build.nsis.allowToChangeInstallationDirectory, true);
});
