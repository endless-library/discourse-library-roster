import DiscourseRoute from "discourse/routes/discourse";
import { fetchRoster } from "../lib/library-roster-cache";

export default class LibraryRosterRoute extends DiscourseRoute {
  queryParams = {
    view: { refreshModel: true },
    tool: { refreshModel: true },
    panel: { refreshModel: true },
    month: { refreshModel: true },
    sort: { refreshModel: true },
    direction: { refreshModel: true },
    swap: { refreshModel: true },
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
    return fetchRoster(`/library-roster.json${qs ? `?${qs}` : ""}`);
  }
}
