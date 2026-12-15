# Changelog

What changed, and what breaks. Newest first.

## Unreleased

- **hub: `interrupt`**: another thread (a command on a socket, say) wakes the
  app's `next`, waiting or the next one called, which returns null at once;
  queued events stay for the following `next`.
- **testing: each native call on an arena of its own**: `freenet.testing` runs
  every delegate and contract call (its inputs, the module's allocations, its
  result) on an arena it frees when the call returns, as a node drops the Wasm
  instance (`abi.native_call`, `abi.callAllocator`; Wasm unchanged); the result
  is copied out first. A test of many calls held every call's working memory
  before (one app's simulated node: 3.6 GB, now 0.3 GB).
- **testing: native secrets freed**: in native builds an overwritten secret's
  old value, and a removed secret's key and value, are freed. A slice
  `testing.secret` returns lasts until that key is set or removed again.
- **hub: a long-running native program's connections to its node**.
  `hub.Hub` keeps connections by role: **D** (`registerDelegate`,
  `send`, the app's `get`/`put`/`update`; one in flight in order; any
  timeout closes D, a request in flight when D is lost is never sent again,
  a new D registers the delegates again first; `closeWindow` drops D under a
  contract request just before the slot's end), **P** (`probe`: gets of
  contracts that may be missing, several in flight, matched by contract) and
  **S1..Sk** (`follow`, `hold`, `forget`, `copy`; at most
  `max_per_subscription_connection` (400) each, a cap refusal from the node
  marks the S full and moves the follow; up to 8 in flight matched by
  contract; a timed-out request leaves an orphan whose late answer is
  dropped; only an error naming nothing closes an S; after a reconnect each
  follow subscribes again and catches up with a get). One reader thread a
  connection only appends what it reads; `next(deadline)` does the rest on
  the app's thread and returns events (`answer`, `changed`, `follow_lost`,
  `connection`). A failure keeps the delegate's own words apart from the
  node's wrapping (`cause`, `node_text`) and the node's delegate backoff as
  `rate_limited` with `retry_after_ms`; the Hub never retries on its own.
  Recycling an S that holds forgotten subscriptions waits for an
  Unsubscribe in freenet-core: `Options.recycle` is the seam, `counts` its
  input. New `follow.Follower` and `follow.Merger.of(Impl)` (a contract's
  merge and summary, natively). `client`: `beginSplit`, `receiveMessage`,
  `writeMessage` (one thread reads while another writes; pings answered by
  the next write), `Request` (a request encoded in place), `Failure.names`
  and `keyed`, `isAuthRefusal` and `DelegateReply.decode` public. Native
  only. Breaks nothing.

- **sitereader: a signed site read back, natively.** `sitereader.read(gpa,
  source, site_id, options)` gets a site's state from anything with
  `get(gpa, id) !?[]u8` (the Zig client, or an app's own connection) and
  `parse` unpacks it: the release number, the archive's files by name, and
  freenet-pack's embedded table from the packed `freenet.js` (each delegate's
  name, Wasm, key, code hash and parameters, each contract's name, Wasm and
  code hash, the app's id), every hash and key checked against its Wasm. With
  `public_key` it checks the signature too; `max_unpacked` (256 MiB) bounds
  the archive. `zig build test` checks it on a site freenet-pack builds. For a
  native program that serves a release of its own app's site. Breaks nothing.

- **contract.native: a contract's functions called natively.**
  `contract.native.Native(Impl)` has `validate`, `update`, `summarize` and
  `delta`, calling `Impl` directly with the caller's allocator (an arena)
  and mapping errors as the Wasm entry points do (tested against them for
  every outcome), so a native program can merge a followed copy as the node
  does. `testing.ContractError`/`Outcome` are now these types (the same
  fields). In no Wasm module: every module's code hash is unchanged. Breaks
  nothing.

- **client: app grants, subscriptions, the delegate backoff, shutdown**.
  New `freenet.grants` (native): `Node.request`, `poll`,
  `wait` on the node's `/v1/app-grants/request` endpoints (freenet 0.2.167+),
  `saveToken`/`loadToken` (0600, written to a temporary file, synced and
  renamed; a token file others can read is refused), `clientName`, `isToken`.
  In `client.zig`: `Options.auth_token` (sent as `Authorization: Bearer`; a
  connection with one acts as the app's page: delegates see `web_app`);
  `subscribe` and `nextNotification` with pushes queued during other
  requests; `lastErrorNotCached`; `shutdown` (unblocks a read from another
  thread, Winsock too); `closeCode`, `closeReason`, `retryAfter`;
  `decodeMessage`, `Response`, `Notification`, `NotificationView` public;
  `httpExchange` (a loopback HTTP/1.1 call); `zig build test-cross` compiles
  the tests for Windows and Linux. docs/internals.md, "The native client".
  **Breaks:** `client.Error` gains `GrantInvalid`, `GrantNotUsableHere`,
  `GrantUnavailable`, `DelegateRateLimited` and `InvalidAuthToken` (an
  exhaustive switch needs arms); `Response` gains `.subscribed` and
  `.notification`; freenet 0.2.173's backoff refusal ("delegate … is rate
  limited after repeated failures; retry in N ms") is now
  `DelegateRateLimited`, not `NodeError`, so code mapping `NodeError` to "the
  delegate said no" (Hive's `keeperCall` maps it to `.refused`) now passes
  this one up instead: wait `retryAfter()` and send again.

- **freenet.js: subscriptions a page can keep under the node's cap.** The node
  refuses a connection's 501st subscription (`MAX_SUBSCRIPTIONS_PER_CLIENT`,
  0.2.167) and frees them only when the connection closes; there is no
  Unsubscribe. A `subscribe` remover and a `follow`'s last `stop()` now remove
  their listener, so a reconnect no longer subscribes to them again; a
  `follow` that failed to start takes no notifications. New:
  `subscriptionCount()` (what the node counts), `liveSubscriptionCount()`,
  `idle()`, `recycle()` (reconnect now, when idle, making only the live ones
  again: callbacks first, holds after, one at a time), `ContractHandle.hold()`
  (a subscription with no callback, read nothing after a reconnect), and
  `FreenetClient.subscriptionCap` (500, for pages to stay under). A Subscribe
  refused at the cap rejects with `err.subscriptionLimit`. Breaks nothing.

- **client: an empty state can read as "not there".** `emptyIsMissing` in
  freenet.js's `connect` and `empty_is_missing` in the Zig client's `Options`:
  `get` answers null for a zero-length state too, and freenet.js's `follow`
  takes no zero-length state. For an app none of whose contracts ever holds
  zero bytes, where a zero-length state is a contract nobody put a state of
  its own into yet (or one a stranger put empty), never a valid empty one.
  Off by default. Breaks nothing.

- **build: one key, many sites.** `key_label` in `addWebApp` and
  `addSignedArchive` signs with a key derived from `signing_key` for the label
  (freenet-pack `--derive <label>`: BLAKE3 key derivation over the key's seed
  and the label), and `addDerivedAppId` gives that site's id before it is
  built. For an app that must move to a new address now and then (a delegate
  whose storage starts empty while the old site keeps working), with one key to
  back up. docs/web-apps.md, "One key, many sites". Breaks nothing.

- **`freenet.time`: the node's clock, for delegates.** `nowMs()` and
  `nowSeconds()` (UTC, since 1970), or null when there is none to read.
  The node writes a raw Rust `chrono::DateTime<Utc>` (freenet-stdlib's
  `time::now` transmutes it back), not a fixed format: this decodes chrono
  0.4.45's layout, the node's, and checks every part of it (year, day of
  the year against the leap flag, weekday flags, seconds, nanoseconds), so a
  changed layout reads as null, never as a wrong time. Contracts mustn't
  read it (freenet-core #5465). Tests: `freenet.testing.setClock(ms)`
  (`reset` sets 2025-01-01). Breaks nothing.

- **client: `lastErrorTransient()`.** Tells a node's network failure (an
  `OperationError` such as "GET response stream assembly failed … after
  exhausting retries", `FailedOperation`, `EmptyRing`, a contract error that
  timed out, …) from a refusal of the request, so a caller can ask again
  instead of giving up. The connection stays usable after either. Breaks
  nothing.

- **build: `addSignedArchive`.** Signs an archive the build made itself into
  the built-in web container (freenet-pack `--archive`): files that aren't an
  app, at an address fixed by the key (`addAppId`), each release replacing
  the one before. Nothing is added (no `freenet.js`) and no reference
  rewritten (no `?v=`), so the archive's bytes don't depend on the release
  number. docs/build.md. Breaks nothing.

- **freenet.js: a lane that doesn't open in time is given up.** A browser
  opens only so many WebSockets to one host and holds the rest in
  CONNECTING, with no error, so on a page with several clients a contract
  request waited for its lane until some other socket closed (minutes: a
  load test of 16 clients in one page stalled). Now a lane not open within
  `FreenetClient.laneOpenMs` (3 s) is closed, its request goes out on the
  main connection, and the client opens no lanes for
  `FreenetClient.laneBackoffMs` (60 s); a warning says so. A page with
  several clients should pass `lanes: 0` to all but one. Breaks nothing.

- **delegates: `d.subscribeContract(id)`.** Sends a
  `SubscribeContractRequest`: the node keeps the contract for the delegate,
  across restarts, and calls it with each new state (`.unsupported`, tag 6;
  its answer is tag 5). Subscribe only to contracts the node holds: for one
  it doesn't, the node holds back the call's replies until it has fetched it.
  256 per delegate. `freenet.testing.subscriptions()` shows them;
  docs/delegates.md, "Subscribing to a contract". Breaks nothing.

- **client: `putWith(..., .{ .subscribe = true })`.** The Zig client's put can
  subscribe its connection to the contract, as freenet.js `put(state, {
  subscribe: true })` does; `put` is `putWith` with the defaults (no
  subscribe), as before. The subscription ends when the connection closes.
  Breaks nothing.

- **freenet.js: `follow(fn, { resubscribeMs })`.** The shortest time between
  two Subscribes with a new summary (default 0: one after each burst, as
  before). A contract that changes several times a second got a Subscribe
  after nearly every change; with it, changes still arrive at once, as
  deltas against a summary at most that old. Followers of one contract share
  the copy; the smallest value counts. Breaks nothing.

- **freenet.js: keepalive, catch-up, named connections.** An idle main
  connection was dropped by the node after a while (the page logged "the
  network connection was lost"); now, after `keepAliveMs` (default
  `FreenetClient.keepAliveMs` = 30 s) with nothing going over it, it sends a
  `NodeQueries(ConnectedPeers)` probe (no answer within `probeMs`
  reconnects). After a reconnect, every subscribed contract is read again
  and its `subscribe` callbacks get `{ state, catchUp: true }` (`follow`
  takes the state), so a change made while disconnected shows. Lanes don't
  reconnect by themselves any more: a dropped lane is replaced when next
  needed, and a `get` that was out on it is sent once more. Warnings say
  which connection: `freenet.js (main)`, `freenet.js (lane N)`. Breaks: a
  `subscribe` callback can get an update after a reconnect that the node
  didn't send (`catchUp: true`); `keepAliveMs: 0` turns the probe off.

- **freenet.js: several requests at once (lanes).** A connection answers one
  request at a time (replies carry no request id), so on a network node one
  `get` of a contract nobody had (6–8 s) held up every request behind it.
  Contract gets, puts and updates now go out on up to `lanes` extra
  connections (`FreenetClient.connect({ lanes })`, default
  `FreenetClient.lanes` = 4), picked by the contract id: one contract's
  requests keep their order, different contracts go out at once.
  Subscriptions (and a `get`/`put` with `subscribe: true`), notifications
  and delegates stay on the main connection. Lanes open on first use and
  close after `FreenetClient.laneIdleMs` (60 s) idle. A local node accepts
  the extra connections from one page (checked). Breaks: a page now opens up
  to 5 WebSocket connections; `lanes: 0` keeps the old single connection.

- **freenet.js: a request that times out fails alone.** Before, a timeout
  closed the connection (a late reply could have answered the next
  request), so on a network node one `get` of a contract nobody had put yet
  stalled the page for 30 s and then dropped every request in flight. Now
  the timed-out request rejects (an `Error` with `timedOut: true`) and is
  kept as an orphan whose late answer is dropped; requests name their
  contract, so a late error naming it is dropped too. Before the next
  request, the client checks the node is there (anything it sent, or a
  `NodeQueries(ConnectedPeers)` probe) and reconnects only if nothing comes
  within `FreenetClient.probeMs` (10 s). `get`/`getText` take `timeoutMs`.
  Subscriptions survive a timeout. Breaks: a timeout no longer reconnects
  by itself; code that relied on that (none known) now sees the probe
  decide.

- **freenet-pack versions a page's own files.** In each packed `.html`
  file, `src="name"` and `href="name"` naming a file of the site
  (`freenet.js` included) become `name?v=<release>`
  (`webapp.versionRefs`). The node serves a page with `cache-control:
  no-store` but its files with only validators, so after an update Safari
  kept an old stylesheet beside a new script. External and absolute URLs,
  values with a query or fragment, and other attributes are left alone. The
  web container is unchanged (same code, same app id), and the same release
  number still gives the same bytes. Nothing breaks.

- **Native client: the timeout works on Windows.** Zig 0.17's `Io.Threaded`
  can't time a socket read or write on Windows (`error.ConcurrencyUnavailable`
  from `operateTimeout`), so there each read and write runs on a task of its
  own that is canceled at the deadline. A missed deadline is `error.Timeout`
  with the same `lastError()` text as elsewhere. Other systems keep the timed
  operations. Not yet run on Windows itself: the tests force this path on any
  system (run on macOS), and the client cross-compiles for x86_64- and
  aarch64-windows. Nothing breaks.
- **Native client: a request timeout.** `Client.connectWith(gpa, io, host,
  port, .{ .timeout = .fromSeconds(60) })` (or setting `c.timeout`) makes the
  WebSocket handshake and each `get`, `update` and `put` give up after that
  long, sending included, with `error.Timeout`; `lastError()` then says "the
  node at <host:port> didn't answer in <n> s". The connection is given up
  after a timeout (later calls: `error.ConnectionClosed`). `connect` keeps
  its signature and still waits forever. The TCP connect itself is left to
  the system: Zig 0.17's `ConnectOptions.timeout` isn't implemented on
  POSIX. Native only; Wasm modules are unaffected. Nothing breaks.
