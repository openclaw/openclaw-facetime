import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";

function runNativeCheck(sources: string[], generatedSource?: string, helperImages = false) {
  const outputDir = mkdtempSync(path.join(tmpdir(), "facetime-helper-check."));
  const binary = path.join(outputDir, "native-check");
  try {
    if (generatedSource) {
      const source = path.join(outputDir, "dispatch-check.m");
      writeFileSync(source, generatedSource);
      sources = [...sources, source];
    }
    const images: string[] = [];
    if (helperImages) {
      for (const name of ["A", "B"]) {
        const image = path.join(outputDir, `helper-${name}.dylib`);
        execFileSync("/usr/bin/clang", [
          "-fobjc-arc", "-framework", "Foundation", "-dynamiclib",
          "-undefined", "dynamic_lookup", "-DHELPER_IMAGE", `-DHelper=Helper${name}`,
          ...sources, "-o", image,
        ]);
        images.push(image);
      }
    }
    execFileSync("/usr/bin/clang", [
      "-fobjc-arc",
      "-framework",
      "Foundation",
      "-framework",
      "Security",
      ...sources,
      "-o",
      binary,
    ]);
    execFileSync(binary, images);
  } finally {
    rmSync(outputDir, { recursive: true, force: true });
  }
}

// Compile the real dispatcher against synthetic calls without loading a helper into an app.
const helper = readFileSync("helper/FaceTimeHelper/FaceTimeHelper.m", "utf8");

function between(start: string, end: string) {
  const first = helper.indexOf(start);
  const last = helper.indexOf(end, first + start.length);
  expect(first, start).toBeGreaterThanOrEqual(0);
  expect(last, end).toBeGreaterThan(first);
  return helper.slice(first, last);
}

function branch(action: string, next?: string) {
  const start = `} else if ([event isEqualToString:@"${action}"]) {\n`;
  const end = next ? `\n    } else if ([event isEqualToString:@"${next}"])` : "\n    } else {\n";
  return between(start, end).slice(start.length);
}

function actionFields() {
  return between('NSString *event = dictionary[@"action"];', 'DLog("FACETIMEHELPER: Authenticated action');
}

function runFixture(name: string, fragments: Record<string, string>, helperImages = false) {
  let fixture = readFileSync(`helper/tests/${name}.m`, "utf8");
  for (const [key, source] of Object.entries(fragments)) {
    const marker = `/* OPENCLAW_${key} */`;
    expect(fixture.split(marker), marker).toHaveLength(2);
    fixture = fixture.replace(marker, () => source);
  }
  runNativeCheck([], fixture, helperImages);
}

describe("FaceTime helper native contracts", () => {
  // Allow for cold compiler startup on macOS CI.
  const timeout = 20_000;

  it("rejects same-session replay and envelopes captured before reconnect", { timeout }, () => {
    runNativeCheck([
      "helper/FaceTimeHelper/ConnectionAuthentication.m",
      "helper/tests/ConnectionAuthenticationTests.m",
    ]);
  });

  it("validates transaction and set-muted JSON before changing call audio", { timeout }, () => {
    const fallback = "\n    } else {\n";
    const unknownStart = helper.lastIndexOf(fallback);
    const unknownEnd = helper.indexOf("\n    }\n}", unknownStart);
    runFixture("SetMutedDispatchTests", {
      CALL_FOR_ACTION: between("static TUCall *FindCallOrReplyAbsent(", "static BOOL ApplyOutboundSafetyMute("),
      ACTION_FIELDS: actionFields(),
      ANSWER_ACTION_FIELDS: actionFields(),
      ANSWER_BRANCH: between('    if ([event isEqualToString:@"answer-call"]', '\n    } else if ([event isEqualToString:@"leave-call"])'),
      UNKNOWN_ACTION_ELSE: helper.slice(unknownStart + fallback.length, unknownEnd),
      SET_MUTED_BODY: branch("set-muted", "start-transmission"),
    });
  });

  it("keeps outgoing lookup off non-FaceTime audio and retained ownership", { timeout }, () => {
    runFixture("FindOutgoingDispatchTests", {
      OUTBOUND_LOOKUP: between("static BOOL CallsShareCarrierIdentity(", "static void ReleaseRetainedOutboundCall("),
      FIND_OUTGOING_BODY: branch("find-outgoing-call", "cancel-outgoing-call"),
      CANCEL_OUTGOING_BODY: branch("cancel-outgoing-call"),
    });
  });

  it("retains exact carrier identity when safety checks fail after dialing", { timeout }, () => {
    runFixture("OutboundCallReconciliationTests", {
      START_CALL_BODY: branch("start-call", "find-outgoing-call"),
    });
  });

  it("replies when an authenticated action is unknown", { timeout }, () => {
    const fallback = "\n    } else {\n";
    const start = helper.lastIndexOf(fallback);
    const end = helper.indexOf("\n    }\n}", start);
    expect(start).toBeGreaterThan(0);
    expect(end).toBeGreaterThan(start);
    runFixture("UnknownActionDispatchTests", {
      ACTION_FIELDS: actionFields(),
      UNKNOWN_ACTION_ELSE: helper.slice(start + fallback.length, end),
    });
  });

  it("stops the previous helper poll owner on reinjection", { timeout }, () => {
    runFixture("HelperPollOwnerTests", {
      POLL_LIFECYCLE: between("-(void)openclaw_stopHelperPolling {", "\n-(void) initializeNetworkController {"),
      POLL_METHOD: between("-(void) pollCallStatuses {", "-(void) callStatusChanged:"),
    }, true);
  });
});
