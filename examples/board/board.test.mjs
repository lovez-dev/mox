import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";

const source = await readFile(new URL("./board.js", import.meta.url), "utf8");

function element() {
  return {
    disabled: false,
    checked: false,
    listeners: new Map(),
    addEventListener(name, listener) {
      this.listeners.set(name, listener);
    },
  };
}

function fixture(fetch) {
  const submit = element();
  const checkbox = element();
  const remove = element();
  const form = element();
  form.elements = { title: { value: "Test task" } };
  form.querySelector = () => submit;
  const notice = { textContent: "" };
  const row = {
    dataset: { id: "1" },
    querySelector: (selector) => (selector === ".delete" ? remove : checkbox),
  };
  const timers = new Map();
  const windowEvents = new Map();
  let timerId = 0;
  let reloads = 0;
  const context = vm.createContext({
    AbortController,
    fetch,
    document: {
      querySelector: (selector) => (selector === "#notice" ? notice : form),
      querySelectorAll: () => [row],
    },
    window: {
      location: {
        reload() {
          reloads += 1;
        },
      },
      addEventListener: (name, listener) => windowEvents.set(name, listener),
      setTimeout(callback, timeoutMs) {
        assert.equal(timeoutMs, 10_000);
        timers.set(++timerId, callback);
        return timerId;
      },
      clearTimeout: (id) => timers.delete(id),
    },
  });
  vm.runInContext(source, context);

  return {
    submit,
    checkbox,
    remove,
    notice,
    timers,
    reloads: () => reloads,
    create: () => form.listeners.get("submit")({ preventDefault() {} }),
    toggle: () => checkbox.listeners.get("change")(),
    delete: () => remove.listeners.get("click")(),
    hide: () => windowEvents.get("pagehide")(),
    expire: () => [...timers.values()].forEach((callback) => callback()),
  };
}

function pendingFetch(onRequest) {
  return (url, options) => {
    onRequest?.(url, options);
    return new Promise((resolve, reject) => {
      options.signal.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
    });
  };
}

test("successful mutations reload once, suppress duplicates and release their timer", async () => {
  let complete;
  let calls = 0;
  const page = fixture((url, options) => {
    calls += 1;
    assert.equal(url, "/api/tasks");
    assert.equal(options.method, "POST");
    assert.deepEqual(JSON.parse(options.body), { title: "Test task" });
    return new Promise((resolve) => {
      complete = resolve;
    });
  });

  const pending = page.create();
  assert.equal(page.submit.disabled, true);
  await page.create();
  assert.equal(calls, 1);
  complete({ ok: true });
  await pending;

  assert.equal(page.reloads(), 1);
  assert.equal(page.submit.disabled, false);
  assert.equal(page.timers.size, 0);
});

test("a timeout aborts the request and restores the checkbox", async () => {
  let signal;
  const page = fixture(pendingFetch((_, options) => {
    signal = options.signal;
  }));
  page.checkbox.checked = true;

  const pending = page.toggle();
  assert.equal(page.checkbox.disabled, true);
  page.expire();
  await pending;

  assert.equal(signal.aborted, true);
  assert.match(page.notice.textContent, /timed out/);
  assert.equal(page.checkbox.checked, false);
  assert.equal(page.checkbox.disabled, false);
  assert.equal(page.reloads(), 0);
  assert.equal(page.timers.size, 0);
});

test("leaving the page cancels every active request and releases controls", async () => {
  const signals = [];
  const page = fixture(pendingFetch((_, options) => signals.push(options.signal)));

  const creating = page.create();
  const deleting = page.delete();
  page.hide();
  await Promise.all([creating, deleting]);

  assert.equal(signals.length, 2);
  assert.ok(signals.every((signal) => signal.aborted));
  assert.match(page.notice.textContent, /cancelled/);
  assert.equal(page.submit.disabled, false);
  assert.equal(page.remove.disabled, false);
  assert.equal(page.reloads(), 0);
  assert.equal(page.timers.size, 0);
});

test("HTTP failures use validated messages and tolerate malformed error bodies", async () => {
  for (const payload of [{ error: "Task limit reached" }, { error: 42 }, null, "invalid-json"]) {
    const page = fixture(async () => ({
      ok: false,
      async json() {
        if (payload === "invalid-json") {
          throw new SyntaxError("invalid JSON");
        }
        return payload;
      },
    }));

    await page.delete();

    const message = typeof payload?.error === "string" ? payload.error : "Unable to save task";
    assert.equal(page.notice.textContent, message);
    assert.equal(page.remove.disabled, false);
    assert.equal(page.reloads(), 0);
    assert.equal(page.timers.size, 0);
  }
});

test("network failures are normalized and a later retry can succeed", async () => {
  let calls = 0;
  const page = fixture(async () => {
    if (++calls === 1) {
      throw new TypeError("internal network detail");
    }
    return { ok: true };
  });

  await page.create();
  assert.match(page.notice.textContent, /Check your connection/);
  assert.doesNotMatch(page.notice.textContent, /internal/);
  assert.equal(page.submit.disabled, false);
  await page.create();

  assert.equal(page.reloads(), 1);
  assert.equal(page.timers.size, 0);
});
