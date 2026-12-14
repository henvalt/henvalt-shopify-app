/* Browser-only request fencing for the existing HENVALT dashboard. */
(function (root) {
  'use strict';
  root.createHenvaltReportScope = function () {
    let generation = 0, sequence = 0, identity = null, token = null;
    let controller = null, connectionId = null;
    function cancelReport() {
      sequence++;
      if (controller) controller.abort();
      controller = null;
    }
    function setSession(session) {
      const nextIdentity = typeof session?.user?.id === 'string' ? session.user.id : null;
      const nextToken = nextIdentity && typeof session?.access_token === 'string' && session.access_token ? session.access_token : null;
      if (nextIdentity === identity && nextToken === token) return false;
      generation++;
      cancelReport();
      identity = nextIdentity;
      token = nextToken;
      connectionId = null;
      return true;
    }
    function begin() {
      cancelReport();
      controller = new AbortController();
      return Object.freeze({ generation, sequence, token, signal: controller.signal });
    }
    function current(request) {
      return Boolean(request && request.generation === generation && request.sequence === sequence &&
        request.token === token && !request.signal.aborted);
    }
    function bindConnection(request, next) {
      if (!current(request) || typeof next !== 'string' || !next) return { accepted: false, changed: false };
      const changed = connectionId !== next;
      connectionId = next;
      return { accepted: true, changed };
    }
    function forgetConnection(request) {
      if (!current(request)) return false;
      connectionId = null;
      return true;
    }
    return Object.freeze({ setSession, begin, current, bindConnection, forgetConnection,
      get token() { return token; }, get connectionId() { return connectionId; },
      get generation() { return generation; } });
  };
})(globalThis);
