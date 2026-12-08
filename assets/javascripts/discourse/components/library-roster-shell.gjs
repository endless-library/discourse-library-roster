import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { service } from "@ember/service";
import { modifier } from "ember-modifier";
import { ajax } from "discourse/lib/ajax";
import { popupAjaxError } from "discourse/lib/ajax-error";
import getURL from "discourse/lib/get-url";
import DiscourseURL from "discourse/lib/url";
import {
  clearRosterCache,
  prefetchRoster,
} from "../lib/library-roster-cache";

const QUERY_PARAM_KEYS = [
  "view",
  "tool",
  "panel",
  "month",
  "sort",
  "direction",
  "swap",
];

export default class LibraryRosterShell extends Component {
  @service router;
  @tracked loading = false;

  pendingMonthPosition = null;
  pendingHash = null;

  toJsonPath(rawUrl) {
    const parsed = new URL(rawUrl, window.location.origin);
    const path = parsed.pathname.endsWith(".json")
      ? parsed.pathname
      : `${parsed.pathname}.json`;
    return `${path}${parsed.search}`;
  }

  queryParamsFromUrl(url) {
    const queryParams = {};
    for (const key of QUERY_PARAM_KEYS) {
      queryParams[key] = url.searchParams.get(key) || null;
    }
    return queryParams;
  }

  navigateToRoster(url, { replace = false } = {}) {
    this.pendingHash = url.hash || null;
    const queryParams = this.queryParamsFromUrl(url);
    const method = replace ? "replaceWith" : "transitionTo";
    this.router[method]("libraryRoster", { queryParams });
  }

  applyOptimisticUpdate(form, submitter, formData) {
    const operation = formData.get("operation");
    const button = submitter || form.querySelector("button[type='submit'], button:not([type])");

    if (
      button?.hasAttribute("aria-pressed") &&
      (operation === "preference" ||
        operation === "weekday_availability" ||
        operation === "review_dates")
    ) {
      const group = form.closest("fieldset, .el-roster__review-actions");
      if (group && operation !== "weekday_availability") {
        group
          .querySelectorAll("button[aria-pressed='true']")
          .forEach((other) => other.setAttribute("aria-pressed", "false"));
        button.setAttribute("aria-pressed", "true");
      } else {
        const pressed = button.getAttribute("aria-pressed") === "true";
        button.setAttribute("aria-pressed", String(!pressed));
      }
      return;
    }

    if (operation === "block" || operation === "unblock") {
      if (button) {
        button.textContent =
          operation === "block"
            ? button.textContent.replace(/^Block\b/, "Unblock")
            : button.textContent.replace(/^Unblock\b/, "Block");
      }
      return;
    }

    if (operation === "volunteer" || operation === "cover" || operation === "withdraw_signup") {
      const details = form.closest("details.el-roster__volunteer");
      if (details) {
        details.open = false;
      }
      if (button) {
        button.textContent =
          operation === "withdraw_signup" ? "Withdrawing…" : "Saving…";
        button.disabled = true;
      }
    }
  }

  applyPostResponse(data, element) {
    if (data?.url) {
      const parsed = new URL(data.url, window.location.origin);
      this.pendingHash = parsed.hash || null;
      window.history.replaceState(window.history.state, "", data.url);
    }
    if (element && typeof data?.html === "string") {
      element.innerHTML = data.html;
      this.enhanceFilterableSelects(element);
      this.syncImportMapSelects(element);
      if (!this.restoreMonthScroll(element)) {
        this.scrollToPendingHash();
      }
    }
    this.args.onUpdate?.(data);
  }

  restoreMonthScroll(container) {
    const pos = this.pendingMonthPosition;
    if (!pos) {
      return false;
    }
    this.pendingMonthPosition = null;
    const month = container.querySelector(".el-roster__month");
    if (month) {
      month.style.minHeight = `${Math.max(
        0,
        pos.top +
          window.innerHeight -
          month.getBoundingClientRect().top -
          window.scrollY
      )}px`;
      if (pos.keyboard) {
        const control = [...month.querySelectorAll("[data-month-move]")].find(
          (link) => link.dataset.monthMove === pos.control
        );
        (control || month.querySelector("[data-month-move]"))?.focus({
          preventScroll: true,
        });
      }
    }
    window.scrollTo({ top: pos.top, behavior: "instant" });
    return true;
  }

  scrollToPendingHash() {
    const hash = this.pendingHash;
    if (!hash) {
      return;
    }
    this.pendingHash = null;
    const id = hash.startsWith("#") ? hash.slice(1) : hash;
    if (id) {
      document.getElementById(id)?.scrollIntoView();
    }
  }

  enhanceFilterableSelects(container) {
    container.querySelectorAll("select").forEach((select) => {
      if (select.dataset.filterEnhanced || select.options.length < 6) {
        return;
      }
      select.dataset.filterEnhanced = "1";
      select.classList.add("el-roster__native-select-hidden");

      const root = document.createElement("div");
      root.className = "el-roster__combobox";

      const trigger = document.createElement("button");
      trigger.type = "button";
      trigger.className = "el-roster__combobox-trigger";
      trigger.setAttribute("aria-expanded", "false");

      const panel = document.createElement("div");
      panel.className = "el-roster__combobox-panel";
      panel.hidden = true;

      const input = document.createElement("input");
      input.type = "search";
      input.className = "el-roster__combobox-search";
      input.placeholder = "Search…";
      input.setAttribute("aria-label", "Filter options");

      const list = document.createElement("div");
      list.className = "el-roster__combobox-list";
      list.setAttribute("role", "listbox");

      const updateTrigger = () => {
        const selected = select.options[select.selectedIndex];
        trigger.textContent = selected ? selected.textContent : "Choose…";
      };

      const renderOptions = () => {
        const q = input.value.trim().toLowerCase();
        list.innerHTML = "";
        for (const opt of select.options) {
          if (!opt.value && select.required) {
            continue;
          }
          if (opt.dataset.takenElsewhere === "1" && !opt.selected) {
            continue;
          }
          if (q && !opt.textContent.toLowerCase().includes(q)) {
            continue;
          }
          const item = document.createElement("button");
          item.type = "button";
          item.className = "el-roster__combobox-option";
          item.setAttribute("role", "option");
          item.setAttribute("aria-selected", String(opt.selected));
          item.textContent = opt.textContent;
          item.addEventListener("click", () => {
            select.value = opt.value;
            select.dispatchEvent(new Event("change", { bubbles: true }));
            updateTrigger();
            close();
          });
          list.append(item);
        }
      };

      const open = () => {
        container
          .querySelectorAll(".el-roster__combobox-panel:not([hidden])")
          .forEach((p) => {
            p.hidden = true;
            p.previousElementSibling?.setAttribute("aria-expanded", "false");
          });
        input.value = "";
        renderOptions();
        panel.hidden = false;
        trigger.setAttribute("aria-expanded", "true");
        input.focus();
      };

      const close = () => {
        panel.hidden = true;
        trigger.setAttribute("aria-expanded", "false");
      };

      trigger.addEventListener("click", () => (panel.hidden ? open() : close()));
      input.addEventListener("input", renderOptions);
      root.addEventListener("keydown", (e) => {
        if (e.key === "Escape" && !panel.hidden) {
          e.stopPropagation();
          close();
          trigger.focus();
        }
      });
      document.addEventListener("click", (e) => {
        if (!panel.hidden && !root.contains(e.target)) {
          close();
        }
      });

      updateTrigger();
      panel.append(input, list);
      select.parentNode.insertBefore(root, select);
      root.append(select, trigger, panel);
    });
  }

  syncImportMapSelects(container) {
    const form = container.querySelector(".el-roster__import-map");
    if (!form) {
      return;
    }
    const selects = [...form.querySelectorAll("select")];
    const chosen = new Set(selects.map((s) => s.value).filter(Boolean));
    for (const select of selects) {
      for (const option of select.options) {
        if (!option.value || option.value === "__create_guest__") {
          continue;
        }
        const takenElsewhere =
          chosen.has(option.value) && select.value !== option.value;
        option.dataset.takenElsewhere = takenElsewhere ? "1" : "0";
        option.hidden = takenElsewhere;
        option.disabled = takenElsewhere;
      }
    }
  }

  renderRoster = modifier((element, [html]) => {
    element.innerHTML = html || "";
    this.enhanceFilterableSelects(element);
    this.syncImportMapSelects(element);
    if (!this.restoreMonthScroll(element)) {
      this.scrollToPendingHash();
    }
  });

  bindInteractions = modifier((element) => {
    const rosterPath = getURL("/library-roster");
    const exportPath = getURL("/library-roster/export.csv");

    if (
      !window.location.search &&
      (window.location.hash.startsWith("#swap-") ||
        window.location.hash === "#my-next-shift" ||
        window.location.hash === "#workload")
    ) {
      const target = new URL(window.location.href);
      target.searchParams.set(
        "view",
        window.location.hash === "#my-next-shift"
          ? "shifts"
          : window.location.hash === "#workload"
            ? "manage"
            : "swaps"
      );
      if (window.location.hash === "#workload") {
        target.searchParams.set("tool", "workload");
      }
      this.navigateToRoster(target, { replace: true });
    }

    const onClick = (event) => {
      const link = event.target.closest("a[href]");
      if (
        !link ||
        event.button !== 0 ||
        event.ctrlKey ||
        event.metaKey ||
        event.shiftKey ||
        event.altKey ||
        (link.target && link.target !== "_self") ||
        link.hasAttribute("download")
      ) {
        return;
      }

      const url = new URL(link.href, window.location.origin);
      if (url.origin !== window.location.origin || url.pathname === exportPath) {
        return;
      }

      if (url.pathname === rosterPath) {
        if (url.search === window.location.search && url.hash) {
          return;
        }
        event.preventDefault();
        if (link.matches("a[data-month-move]")) {
          this.pendingMonthPosition = {
            top: window.scrollY,
            control: link.dataset.monthMove,
            keyboard: event.detail === 0,
          };
        }
        this.navigateToRoster(url);
        return;
      }

      event.preventDefault();
      DiscourseURL.routeTo(`${url.pathname}${url.search}${url.hash}`);
    };

    const onSubmit = async (event) => {
      const form = event.target.closest("form");
      if (!form) {
        return;
      }

      const action = form.getAttribute("action") || rosterPath;
      const method = (form.getAttribute("method") || "get").toUpperCase();
      const actionUrl = new URL(action, window.location.origin);
      if (actionUrl.pathname === exportPath) {
        return;
      }

      event.preventDefault();
      if (this.loading) {
        return;
      }

      const formData = new FormData(form);
      if (event.submitter?.name) {
        formData.append(event.submitter.name, event.submitter.value || "");
      }

      if (method === "GET") {
        const params = new URLSearchParams();
        for (const [key, value] of formData.entries()) {
          if (typeof value === "string") {
            params.append(key, value);
          }
        }
        actionUrl.search = params.toString();
        this.navigateToRoster(actionUrl);
        return;
      }

      this.applyOptimisticUpdate(form, event.submitter, formData);
      this.loading = true;
      try {
        const data = await ajax(this.toJsonPath(actionUrl.href), {
          type: method,
          data: formData,
          processData: false,
          contentType: false,
        });
        clearRosterCache();
        this.applyPostResponse(data, element);
      } catch (error) {
        element.innerHTML = this.args.model?.html || "";
        popupAjaxError(error);
      } finally {
        this.loading = false;
      }
    };

    const onChange = (event) => {
      if (
        event.target.matches(
          "[data-notification] input[type=checkbox], [data-auto-submit]"
        )
      ) {
        if (event.target.type === "file" && !event.target.files?.length) {
          return;
        }
        event.target.form?.requestSubmit();
      }
      if (event.target.matches("[data-partner-form] input[name=partner_mode]")) {
        const form = event.target.form;
        const active = event.target.value !== "none";
        form.querySelectorAll("[data-partner-field]").forEach((el) => {
          el.hidden = !active;
        });
        const select = form.elements.partner_id;
        if (select) {
          select.disabled = !active;
          select.required = active;
        }
        if (!active) {
          form.requestSubmit();
        }
      }
      if (event.target.matches("[data-pause-form] input[name=first]")) {
        const last = event.target.form.elements.last;
        if (last) {
          last.min = event.target.value || event.target.min;
        }
      }
      if (event.target.matches(".el-roster__import-map select")) {
        this.syncImportMapSelects(element);
      }
      const generateForm = event.target.closest(".el-roster__generate");
      if (generateForm) {
        element.querySelector(".el-roster__proposal")?.remove();
      }
    };

    const onToggle = (event) => {
      const details = event.target;
      if (!details.matches("details.el-roster__volunteer") || !details.open) {
        return;
      }
      element
        .querySelectorAll(".el-roster__volunteer[open]")
        .forEach((other) => {
          if (details !== other) {
            other.open = false;
          }
        });
      details.querySelector("button")?.focus({ preventScroll: true });
    };

    const onKeydown = (event) => {
      const details = event.target.closest(".el-roster__volunteer[open]");
      if (details && event.key === "Escape") {
        details.open = false;
        details.querySelector("summary")?.focus({ preventScroll: true });
      }
    };

    const onPrefetch = (event) => {
      const link = event.target.closest(
        "a[data-month-move], .el-roster__tabs a[href]"
      );
      if (!link) {
        return;
      }
      const url = new URL(link.href, window.location.origin);
      if (url.origin === window.location.origin && url.pathname === rosterPath) {
        prefetchRoster(this.toJsonPath(link.href));
      }
    };

    element.addEventListener("click", onClick);
    element.addEventListener("submit", onSubmit);
    element.addEventListener("change", onChange);
    element.addEventListener("toggle", onToggle, true);
    element.addEventListener("keydown", onKeydown);
    element.addEventListener("pointerover", onPrefetch);
    element.addEventListener("focusin", onPrefetch);

    return () => {
      element.removeEventListener("click", onClick);
      element.removeEventListener("submit", onSubmit);
      element.removeEventListener("change", onChange);
      element.removeEventListener("toggle", onToggle, true);
      element.removeEventListener("keydown", onKeydown);
      element.removeEventListener("pointerover", onPrefetch);
      element.removeEventListener("focusin", onPrefetch);
    };
  });

  <template>
    <div
      class="el-roster-shell"
      aria-busy={{this.loading}}
      {{this.bindInteractions}}
      {{this.renderRoster @model.html}}
    ></div>
  </template>
}
