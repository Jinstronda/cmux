// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * The page's link to the cmux pane that shows it (embedded mode, with the `cmuxEngine` bridge).
 *
 * page -> host, over the same message handler as the bridge:
 *   { type: "location", id: "location", path, threadId, environmentId, boot }
 *     after every resolved route; `boot` is true on the first one of a page load. `threadId` is
 *     set only for a thread of this computer's engine (the primary environment), so the cmux tab
 *     records which chat it shows; a thread of an SSH remote or a linked machine, a draft,
 *     settings or any other page sends null.
 *
 * host -> page, `window.__cmuxEngineHost` (the host calls it with evaluateJavaScript):
 *   openThread(threadId)  shows a thread of this computer's engine (a reopened tab, a deep link)
 *   navigate(path)        shows one of the client's own pages (`/usage`, `/settings/providers?...`)
 *
 * The page or chat the host asks for (by these calls, or in its workspace answer) is the pane's
 * target: it wins over the pane's own landing (workspaceLanding.tsx, the index's draft). A landing
 * checks `cmuxHostHoldsTarget()` before it starts; one already under way when the target came, which
 * moves the page to "/" or a new draft within `TARGET_HOLD_MS`, is sent back to the target.
 *
 * Outside cmux (a plain browser in dev mode) nothing is installed.
 */
import { scopeThreadRef } from "@cmux-engine/client-runtime/environment";
import type { EnvironmentId, ThreadId } from "@cmux-engine/contracts";

import type { AppRouter } from "../router";
import { appAtomRegistry } from "../rpc/atomRegistry";
import { primaryEnvironmentIdAtom } from "../state/primaryEnvironment";
import { buildThreadRouteParams, resolveThreadRouteTarget } from "../threadRoutes";
import { isCmuxEngineBridgeAvailable } from "./bridgeTransport";
import { isCmuxEmbedded } from "./embed";

interface CmuxEngineHost {
  openThread(threadId: string): void;
  navigate(path: string): void;
}

declare global {
  interface Window {
    __cmuxEngineHost?: CmuxEngineHost;
  }
}

/** Ids the engine makes and the host passes back: no path separators, no control characters. */
const THREAD_ID = /^[A-Za-z0-9_.:-]{1,200}$/;

function hasControlCharacter(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) return true;
  }
  return false;
}

/** A client route: one absolute path on this origin, with an optional query. */
function isClientPath(path: string): boolean {
  return (
    path.startsWith("/") &&
    !path.startsWith("//") &&
    path.length <= 2048 &&
    !path.includes("\\") &&
    !hasControlCharacter(path)
  );
}

/** How long after the host's target a move to the index or a new draft counts as a landing, not the person. */
const TARGET_HOLD_MS = 15_000;
/** How many times a landing that moved the page away is sent back to the target. */
const TARGET_RESHOWS = 3;

type HostTarget =
  | { readonly kind: "path"; readonly path: string }
  | { readonly kind: "thread"; readonly threadId: string };

let target: HostTarget | null = null;
let targetAt = 0;
let reshows = 0;
let show: ((target: HostTarget) => void) | null = null;

/** True once the host asked this page for a page or a chat: the pane's landing must not open its own. */
export function cmuxHostHoldsTarget(): boolean {
  return target !== null;
}

/** Shows the page or chat the host's workspace answer names (`route` or `threadId`); false when it names none. */
export function showCmuxHostTarget(answer: {
  readonly route: string | null;
  readonly threadId: string | null;
}): boolean {
  if (answer.threadId !== null && THREAD_ID.test(answer.threadId)) {
    hold({ kind: "thread", threadId: answer.threadId });
    return true;
  }
  if (answer.route !== null && isClientPath(answer.route)) {
    hold({ kind: "path", path: answer.route });
    return true;
  }
  return false;
}

function hold(next: HostTarget): void {
  const same =
    target !== null &&
    (target.kind === "path"
      ? next.kind === "path" && next.path === target.path
      : next.kind === "thread" && next.threadId === target.threadId);
  target = next;
  if (!same) {
    targetAt = Date.now();
    reshows = 0;
  }
  show?.(next);
}

/** A landing's move: to the index or to a new draft, soon after the host's target. */
function isLandingMove(path: string): boolean {
  return (path === "/" || path.startsWith("/draft/")) && Date.now() - targetAt < TARGET_HOLD_MS;
}

/** Runs `use` with this computer's environment id, at once or when the catalog first has it. */
function withPrimaryEnvironment(use: (environmentId: EnvironmentId) => void): void {
  const now = appAtomRegistry.get(primaryEnvironmentIdAtom);
  if (now !== null) {
    use(now);
    return;
  }
  let done = false;
  const unsubscribe = appAtomRegistry.subscribe(primaryEnvironmentIdAtom, (environmentId) => {
    if (done || environmentId === null) return;
    done = true;
    unsubscribe();
    use(environmentId);
  });
}

function post(message: Record<string, unknown>): void {
  window.webkit?.messageHandlers?.cmuxEngine?.postMessage(message);
}

/** Starts the link once, after the router exists. Does nothing outside a cmux pane. */
export function startCmuxHostLink(router: AppRouter): void {
  if (typeof window === "undefined" || !isCmuxEmbedded() || !isCmuxEngineBridgeAvailable()) return;

  let last = "";
  let boot = true;
  const report = () => {
    const target = resolveThreadRouteTarget(router.state.matches.at(-1)?.params ?? {});
    const primary = appAtomRegistry.get(primaryEnvironmentIdAtom);
    const local =
      target?.kind === "server" && primary !== null && target.threadRef.environmentId === primary
        ? target.threadRef
        : null;
    const path = router.state.location.pathname;
    const key = `${path}\n${local?.threadId ?? ""}`;
    if (key === last) return;
    last = key;
    post({
      type: "location",
      id: "location",
      path,
      threadId: local?.threadId ?? null,
      environmentId: local?.environmentId ?? null,
      boot,
    });
    boot = false;
  };

  show = (next) => {
    if (next.kind === "path") {
      if (router.state.location.href !== next.path) router.history.push(next.path);
      return;
    }
    withPrimaryEnvironment((environmentId) => {
      void router.navigate({
        to: "/$environmentId/$threadId",
        params: buildThreadRouteParams(scopeThreadRef(environmentId, next.threadId as ThreadId)),
      });
    });
  };

  // A landing that was already under way when the target came moves the page away from it: back.
  const keepTarget = () => {
    if (target === null || reshows >= TARGET_RESHOWS) return;
    if (!isLandingMove(router.state.location.pathname)) return;
    reshows += 1;
    show?.(target);
  };

  router.subscribe("onResolved", () => {
    report();
    keepTarget();
  });
  // The primary environment can arrive after the first route: a thread route reports its id then.
  appAtomRegistry.subscribe(primaryEnvironmentIdAtom, () => {
    last = "";
    report();
  });

  window.__cmuxEngineHost = {
    openThread(threadId) {
      if (!THREAD_ID.test(threadId)) return;
      hold({ kind: "thread", threadId });
    },
    navigate(path) {
      if (!isClientPath(path)) return;
      hold({ kind: "path", path });
    },
  };

  report();
}
