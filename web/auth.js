(() => {
  const cfg = window.APP_CONFIG || {};
  const root = (cfg.cognitoDomain || "").replace(/\/$/, "");
  const callback = cfg.websiteUrl || location.href.split("?")[0].split("#")[0];
  const key = "task-reminder-session";
  const encode = bytes => btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const random = () => encode(crypto.getRandomValues(new Uint8Array(32)));
  const claims = token => JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0))));
  let refreshPromise;

  async function tokenRequest(params) {
    const res = await fetch(root + "/oauth2/token", {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ client_id: cfg.clientId, ...params }),
    });
    if (!res.ok) throw new Error("Không thể xác thực. Vui lòng đăng nhập lại.");
    return res.json();
  }

  async function start(signup = false) {
    if (!root || !cfg.clientId || location.protocol !== "https:") throw new Error("Chưa cấu hình đăng nhập HTTPS.");
    const verifier = random(), state = random(), nonce = random();
    const challenge = encode(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier))));
    sessionStorage.setItem("task-reminder-oauth", JSON.stringify({ verifier, state, nonce }));
    const params = new URLSearchParams({ client_id: cfg.clientId, response_type: "code", scope: "openid email aws.cognito.signin.user.admin", redirect_uri: callback, state, nonce, code_challenge_method: "S256", code_challenge: challenge });
    location.assign(root + (signup ? "/signup?" : "/login?") + params);
  }

  async function init() {
    const url = new URL(location.href);
    if (url.searchParams.has("code") || url.searchParams.has("error")) {
      const code = url.searchParams.get("code"), state = url.searchParams.get("state");
      history.replaceState(null, "", url.pathname);
      const saved = JSON.parse(sessionStorage.getItem("task-reminder-oauth") || "null");
      sessionStorage.removeItem("task-reminder-oauth");
      if (!saved || !state || state !== saved.state || !code) throw new Error("Phiên đăng nhập không hợp lệ hoặc đã hết hạn.");
      const data = await tokenRequest({ grant_type: "authorization_code", code, redirect_uri: callback, code_verifier: saved.verifier });
      const identity = claims(data.id_token);
      if (identity.nonce !== saved.nonce || identity.aud !== cfg.clientId || identity.iss !== "https://cognito-idp." + cfg.region + ".amazonaws.com/" + cfg.userPoolId) throw new Error("Không thể xác nhận phiên đăng nhập.");
      sessionStorage.setItem(key, JSON.stringify({ ...data, expiresAt: Date.now() + data.expires_in * 1000 }));
    }
    return Boolean(sessionStorage.getItem(key));
  }

  async function accessToken() {
    const session = JSON.parse(sessionStorage.getItem(key) || "null");
    if (!session) throw new Error("Vui lòng đăng nhập.");
    if (Date.now() < session.expiresAt - 60000) return session.access_token;
    if (!session.refresh_token) { sessionStorage.removeItem(key); throw new Error("Phiên đăng nhập đã hết hạn."); }
    if (!refreshPromise) refreshPromise = tokenRequest({ grant_type: "refresh_token", refresh_token: session.refresh_token })
      .then(data => {
        const updated = { ...session, ...data, expiresAt: Date.now() + data.expires_in * 1000 };
        sessionStorage.setItem(key, JSON.stringify(updated));
        return updated.access_token;
      }).catch(error => { sessionStorage.removeItem(key); throw error; }).finally(() => { refreshPromise = null; });
    return refreshPromise;
  }
  function logout() {
    sessionStorage.removeItem(key);
    sessionStorage.removeItem("task-reminder-oauth");
    location.assign(root + "/logout?" + new URLSearchParams({ client_id: cfg.clientId, logout_uri: callback }));
  }
  window.ReminderAuth = { start, init, accessToken, logout };
})();