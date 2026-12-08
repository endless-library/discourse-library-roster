import { tracked } from "@glimmer/tracking";
import { click, render, triggerEvent } from "@ember/test-helpers";
import { module, test } from "qunit";
import { setupRenderingTest } from "discourse/tests/helpers/component-test";
import pretender, { response } from "discourse/tests/helpers/create-pretender";
import LibraryRosterShell from "discourse/plugins/discourse-library-roster/discourse/components/library-roster-shell";
import { clearRosterCache } from "discourse/plugins/discourse-library-roster/discourse/lib/library-roster-cache";

module(
  "Integration | Component | library-roster-shell",
  function (hooks) {
    setupRenderingTest(hooks);

    hooks.beforeEach(function () {
      clearRosterCache();
    });

    test("renders server HTML and prefetches month links on hover", async function (assert) {
      let prefetched = 0;
      pretender.get("/library-roster.json", (request) => {
        if (request.queryParams.month === "2027-01") {
          prefetched += 1;
        }
        return response({
          html: "<main class='el-roster'>January 2027</main>",
          url: "/library-roster?month=2027-01",
        });
      });

      const model = {
        html: `<main class="el-roster">
          <a href="/library-roster?month=2027-01" data-month-move="next">Next</a>
        </main>`,
      };

      await render(<template><LibraryRosterShell @model={{model}} /></template>);

      assert.dom(".el-roster").exists();
      await triggerEvent("a[data-month-move='next']", "pointerover");
      assert.strictEqual(prefetched, 1);
    });

    test("submits POST forms via ajax and replaces rendered HTML", async function (assert) {
      pretender.post("/library-roster.json", () => {
        return response({
          html: `<main class="el-roster"><p class="el-roster__status">Saved</p></main>`,
          url: "/library-roster?view=calendar",
        });
      });

      class State {
        @tracked model = {
          html: `<main class="el-roster">
            <form action="/library-roster" method="post">
              <input type="hidden" name="operation" value="block">
              <button type="submit">Block day</button>
            </form>
          </main>`,
        };

        update = (data) => {
          this.model = data;
        };
      }

      const state = new State();

      await render(
        <template>
          <LibraryRosterShell @model={{state.model}} @onUpdate={{state.update}} />
        </template>
      );
      await click("button[type='submit']");

      assert.dom(".el-roster__status").hasText("Saved");
    });

    test("closes other volunteer details panels when one opens", async function (assert) {
      const model = {
        html: `<main class="el-roster">
          <details class="el-roster__volunteer" id="v1" open>
            <summary>Volunteer 1</summary>
            <button type="button">Confirm 1</button>
          </details>
          <details class="el-roster__volunteer" id="v2">
            <summary>Volunteer 2</summary>
            <button type="button">Confirm 2</button>
          </details>
        </main>`,
      };

      await render(<template><LibraryRosterShell @model={{model}} /></template>);
      const v2 = document.querySelector("#v2");
      v2.open = true;
      await triggerEvent(v2, "toggle");

      assert.dom("#v2").hasAttribute("open");
      assert.dom("#v1").doesNotHaveAttribute("open");
    });
  }
);
