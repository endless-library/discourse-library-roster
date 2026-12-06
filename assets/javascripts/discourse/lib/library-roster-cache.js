import { ajax } from "discourse/lib/ajax";

const cache = new Map();

function normalizeKey(rawUrl) {
  const parsed = new URL(rawUrl, window.location.origin);
  const params = [...parsed.searchParams.entries()]
    .filter(([, value]) => value)
    .sort(([a], [b]) => a.localeCompare(b));
  const qs = new URLSearchParams(params).toString();
  return `${parsed.pathname}${qs ? `?${qs}` : ""}`;
}

export function fetchRoster(url) {
  const key = normalizeKey(url);
  const existing = cache.get(key);
  if (existing) {
    return existing;
  }
  const promise = ajax(url).catch((error) => {
    cache.delete(key);
    throw error;
  });
  cache.set(key, promise);
  return promise;
}

export function prefetchRoster(url) {
  const key = normalizeKey(url);
  if (!cache.has(key)) {
    fetchRoster(url).catch(() => {});
  }
}

export function clearRosterCache() {
  cache.clear();
}
