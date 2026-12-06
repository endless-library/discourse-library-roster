import { ajax } from "discourse/lib/ajax";
import DiscourseRoute from "discourse/routes/discourse";

export default class LibraryRosterRoute extends DiscourseRoute {
  queryParams = {
    view: { refreshModel: true },
    tool: { refreshModel: true },
    panel: { refreshModel: true },
    month: { refreshModel: true },
    sort: { refreshModel: true },
    direction: { refreshModel: true },
  };

  titleToken() {
    return "Library roster";
  }

  model(params) {
    const query = new URLSearchParams();
    for (const [key, value] of Object.entries(params)) {
      if (value) {
        query.set(key, value);
      }
    }
    const qs = query.toString();
    return ajax(`/library-roster.json${qs ? `?${qs}` : ""}`);
  }
}
