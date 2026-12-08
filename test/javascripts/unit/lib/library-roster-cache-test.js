import { setupTest } from "ember-qunit";
import { module, test } from "qunit";
import pretender, { response } from "discourse/tests/helpers/create-pretender";
import {
  clearRosterCache,
  fetchRoster,
  prefetchRoster,
} from "discourse/plugins/discourse-library-roster/discourse/lib/library-roster-cache";

module("Unit | Lib | library-roster-cache", function (hooks) {
  setupTest(hooks);

  hooks.beforeEach(function () {
    clearRosterCache();
  });

  hooks.afterEach(function () {
    clearRosterCache();
  });

  test("deduplicates requests regardless of query parameter order", async function (assert) {
    let calls = 0;
    pretender.get("/library-roster.json", () => {
      calls += 1;
      return response({ html: "<main>ok</main>", url: "/library-roster" });
    });

    const first = await fetchRoster(
      "/library-roster.json?view=calendar&month=2026-12"
    );
    const second = await fetchRoster(
      "/library-roster.json?month=2026-12&view=calendar"
    );

    assert.strictEqual(calls, 1);
    assert.strictEqual(first.html, second.html);
  });

  test("prefetchRoster warms the cache and clearRosterCache invalidates it", async function (assert) {
    let calls = 0;
    pretender.get("/library-roster.json", () => {
      calls += 1;
      return response({ html: `<main>call-${calls}</main>`, url: "/library-roster" });
    });

    prefetchRoster("/library-roster.json?month=2027-01");
    const cached = await fetchRoster("/library-roster.json?month=2027-01");
    assert.strictEqual(calls, 1);
    assert.strictEqual(cached.html, "<main>call-1</main>");

    clearRosterCache();
    const fresh = await fetchRoster("/library-roster.json?month=2027-01");
    assert.strictEqual(calls, 2);
    assert.strictEqual(fresh.html, "<main>call-2</main>");
  });
});
