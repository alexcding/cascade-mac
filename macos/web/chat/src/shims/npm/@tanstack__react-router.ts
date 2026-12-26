// Shim of the npm package @tanstack/react-router.
//
// The pages have no router. Synara's vendored modules still read route params (toast.tsx scopes
// thread toasts by the route's threadId), a route's search and the app history (appNavigation.ts).
// This answers them with no params and a history that goes nowhere.
type Location = { pathname: string; search: string; hash: string; href: string; state: Record<string, unknown> };
type Listener = (event: { location: Location; action: { type: string } }) => void;

function createHistory() {
  const listeners = new Set<Listener>();
  const location: Location = { pathname: "/", search: "", hash: "", href: "/", state: { __TSR_index: 0 } };
  return {
    location,
    length: 1,
    subscribe(listener: Listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    push() {},
    replace() {},
    go() {},
    back() {},
    forward() {},
    canGoBack: () => false,
    flush() {},
    block: () => () => undefined,
    createHref: (path: string) => path,
    destroy() {},
    notify() {},
  };
}

export const createBrowserHistory = createHistory;
export const createHashHistory = createHistory;
export const createMemoryHistory = (_options?: unknown) => createHistory();

const EMPTY: Record<string, unknown> = {};
type SelectOptions<T> = { strict?: boolean; select?: (value: Record<string, unknown>) => T };

export function useParams<T = Record<string, unknown>>(options?: SelectOptions<T>): T {
  return (options?.select ? options.select(EMPTY) : EMPTY) as T;
}

export function useSearch<T = Record<string, unknown>>(options?: SelectOptions<T>): T {
  return (options?.select ? options.select(EMPTY) : EMPTY) as T;
}

export function useNavigate() {
  return async (_options?: unknown) => undefined;
}
