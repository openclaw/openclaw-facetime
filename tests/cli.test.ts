import { spawnSync } from "node:child_process";
import { expect, it } from "vitest";

it.each([
  ["inject-helper", "--app", "Phone"],
  ["inject-helper-terminal"],
  ["build-helper-macabi", "--if-needed"],
  ["build-capture"],
  ["build-driver"],
  ["build-native-release"],
  ["ensure-helper-ipc-key"],
  ["install-driver", "--ensure"],
  ["install-driver", "--status"],
  ["verify-native-release", "fixture.zip"],
])("prints help before running %s", (script, ...args) => {
  const result = spawnSync("/bin/bash", [`scripts/${script}.sh`, ...args, "--help"], {
    encoding: "utf8",
    env: { PATH: "/usr/bin:/bin", HOME: "/nonexistent" },
    timeout: 5000,
  });
  expect(result.status).toBe(0);
  expect(result.stdout).toMatch(/^Usage: /);
  expect(result.stderr).toBe("");
});

it.each([[], [""], ["  "], ["--check"]].map((value) => ({ value })))(
  "rejects an invalid --app argument $value",
  ({ value }) => {
    const result = spawnSync("/bin/bash", ["scripts/inject-helper.sh", "--app", ...value], {
      encoding: "utf8",
      env: { PATH: "/usr/bin:/bin", HOME: "/nonexistent" },
      timeout: 5000,
    });
    expect(result.status).toBeGreaterThan(0);
    expect(result.stderr).toContain("--app");
  },
);
