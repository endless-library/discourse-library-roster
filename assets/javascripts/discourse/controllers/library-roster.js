import Controller from "@ember/controller";

export default class LibraryRosterController extends Controller {
  queryParams = ["view", "tool", "panel", "month", "sort", "direction"];

  view = null;
  tool = null;
  panel = null;
  month = null;
  sort = null;
  direction = null;
}
