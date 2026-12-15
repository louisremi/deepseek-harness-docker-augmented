# Using the Harness from a remote browser: the two patches

Stock dsh assumes its browser runs next to it. This image is used from a phone
or another machine, often as an installed PWA, and two parts of dsh stand in
the way. Both live in code compiled into dsh (the session cookie's `SameSite`
value; the request-source fence), so the image changes them with build-time
patches that are **guarded**: if upstream changes the code they rely on, the
build fails instead of shipping an unpatched image. Every variant carries both.

## SameSite=Lax session cookie

dsh sets its session cookie with `SameSite=Strict`. An installed Android PWA
launches through an intent-initiated navigation, which a `Strict` cookie does
not follow, so the PWA could never stay signed in. The image rewrites the
cookie to `SameSite=Lax`. The build asserts that the `Strict` string it
replaces still exists; if upstream ever ships `Lax` itself, the step still
passes.

## Cross-site page loads are admitted

Since dsh 0.2.3, a request the browser marks `Sec-Fetch-Site: cross-site` gets
a bare `403 forbidden` on every route, before sign-in, with no setting to
change it (`--trusted-host` does not help). Launching the installed PWA,
following a link to the Harness from another site, and returning from a
sign-in provider on another site are all such requests, so they ended on a
black page reading `forbidden`, while the same address typed into the browser
worked. dsh 0.2.2 checked only `/api` and `/connect`.

The patch admits only a **top-level page load**: a `GET`/`HEAD` in a tab or
window (`Sec-Fetch-Mode: navigate`, `Sec-Fetch-Dest: document`, not a
WebSocket upgrade) outside `/api` and `/connect`. dsh still checks the Host and
the `Origin`, still asks for a session, and still refuses every other
cross-site request: a form post, a `fetch()`, a frame, a WebSocket, and
anything under `/api` or `/connect`.

**What it costs:** another site can make your browser open a page of your
Harness, as any link can. It cannot read the page, and every action the app
takes goes through `/api`, which stays closed to it. A plugin route that
changes something on a plain `GET` page load could be triggered that way;
none that ships in this image does (dsh-github-login uses `POST /auth/github/logout`
and rejects `GET` with `405`; the closest is dsh-oidc-login's `GET /auth/logout`,
which can sign you out).

**How it is tested:** the build runs dsh's own check, unpatched and patched,
over ~3.4 million requests and fails if any decision other than a cross-site
top-level page load outside `/api` and `/connect` changed
([scripts/test-dsh-fence.mjs](../scripts/test-dsh-fence.mjs)). The patch
itself is [scripts/patch-dsh-fence.mjs](../scripts/patch-dsh-fence.mjs).

This is a deliberate deviation from dsh, reported upstream in
[runzhliu/deepseek-harness-docker#52](https://github.com/runzhliu/deepseek-harness-docker/issues/52)
(the software repository, `deepseek-ai/deepseek-harness`, has issues
disabled). When a dsh release admits these page loads itself, the patch is
removed: the build's test reports it, and
[maintenance/bump-upstream.md](maintenance/bump-upstream.md) lists everything
to delete.

## Is my image patched?

A `forbidden` page can also come from the Host check, when the name you use
is not declared with `--trusted-host` (see
[Behind a reverse proxy](install.md#behind-a-reverse-proxy)). To tell the two
apart, run inside the container:

```bash
curl -o /dev/null -w '%{http_code}\n' -H 'Sec-Fetch-Site: cross-site' \
  -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document' http://127.0.0.1:3080/
```

It answers `401` on this image (the page load is admitted, then asks for
sign-in) and `403` on an older or a plain upstream one.
