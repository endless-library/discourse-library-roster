import Controller from "@ember/controller";
import { action } from "@ember/object";
import { tracked } from "@glimmer/tracking";

export default class LibraryRosterController extends Controller {
  queryParams = ["view", "tool", "panel", "month", "sort", "direction", "swap"];

  @tracked model;
  view = null;
  tool = null;
  panel = null;
  month = null;
  sort = null;
  direction = null;
  swap = null;

  @action
  updateModel(data) {
    this.model = data;
  }
}
