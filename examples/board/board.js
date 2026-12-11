"use strict";

const requestTimeoutMs = 10_000;
const pendingRequests = new Set();
const form = document.querySelector("#create-task");
const notice = document.querySelector("#notice");

class RequestError extends Error {
  constructor(code, message) {
    super(message);
    this.name = "RequestError";
    this.code = code;
  }
}

window.addEventListener("pagehide", () => {
  for (const controller of pendingRequests) {
    controller.abort();
  }
});

async function sendMutation(url, method, value) {
  const controller = new AbortController();
  let isTimedOut = false;
  const timeout = window.setTimeout(() => {
    isTimedOut = true;
    controller.abort();
  }, requestTimeoutMs);
  pendingRequests.add(controller);

  try {
    const response = await fetch(url, {
      method,
      headers: value === undefined ? {} : { "Content-Type": "application/json" },
      body: value === undefined ? undefined : JSON.stringify(value),
      signal: controller.signal,
    });
    if (!response.ok) {
      let message = "Unable to save task";
      try {
        const payload = await response.json();
        if (payload !== null && typeof payload.error === "string") {
          message = payload.error;
        }
      } catch {
        // An empty or invalid error body must not hide the HTTP failure.
      }
      throw new RequestError("http_error", message);
    }
  } catch (error) {
    if (isTimedOut) {
      throw new RequestError("timeout", "The request timed out. Please try again.");
    }
    if (controller.signal.aborted) {
      throw new RequestError("cancelled", "The request was cancelled.");
    }
    if (error instanceof RequestError) {
      throw error;
    }
    throw new RequestError("network_error", "Unable to save task. Check your connection.");
  } finally {
    window.clearTimeout(timeout);
    pendingRequests.delete(controller);
  }
}

async function mutate(url, method, value) {
  notice.textContent = "Saving...";
  try {
    await sendMutation(url, method, value);
    window.location.reload();
    return true;
  } catch (error) {
    notice.textContent = error instanceof RequestError ? error.message : "Unable to save task";
    return false;
  }
}

form.addEventListener("submit", async (event) => {
  event.preventDefault();
  const button = form.querySelector("button");
  if (button.disabled) {
    return;
  }

  button.disabled = true;
  try {
    await mutate("/api/tasks", "POST", { title: form.elements.title.value });
  } finally {
    button.disabled = false;
  }
});

document.querySelectorAll(".tasks li[data-id]").forEach((row) => {
  const url = `/api/tasks/${row.dataset.id}`;
  const checkbox = row.querySelector('input[type="checkbox"]');
  checkbox.addEventListener("change", async () => {
    if (checkbox.disabled) {
      return;
    }

    const done = checkbox.checked;
    checkbox.disabled = true;
    try {
      if (!(await mutate(url, "PATCH", { done }))) {
        checkbox.checked = !done;
      }
    } finally {
      checkbox.disabled = false;
    }
  });

  const button = row.querySelector(".delete");
  button.addEventListener("click", async () => {
    if (button.disabled) {
      return;
    }

    button.disabled = true;
    try {
      await mutate(url, "DELETE");
    } finally {
      button.disabled = false;
    }
  });
});
