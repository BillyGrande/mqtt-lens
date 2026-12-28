// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/mqtt_lens"
import topbar from "../vendor/topbar"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")

const liveSocket = new LiveSocket("/live", Socket, {
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks},
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// The server refuses the WebSocket of a page with no valid session, and the
// browser does not show the status of this refusal to the page. So after a
// failed socket, ask the server over HTTP. Only a redirect to /login ends the
// session: a server that does not answer, or answers with an error, changes
// nothing, and the socket keeps trying.
const socket = liveSocket.getSocket()
// Failed tries after which a page with a valid session loads again one time. Its
// CSRF token can be old (a new login in an other tab).
const failuresBeforeReload = 10
const reloadedKey = "mqtt-lens:socket-reload"
let failures = 0
let checking = false

async function checkSession() {
  if (checking) return
  checking = true
  try {
    const response = await fetch("/", {method: "HEAD", cache: "no-store", credentials: "same-origin"})
    if (response.redirected && new URL(response.url).pathname === "/login") {
      liveSocket.disconnect()
      window.location.assign("/login")
    } else if (response.ok && failures >= failuresBeforeReload && !sessionStorage.getItem(reloadedKey)) {
      sessionStorage.setItem(reloadedKey, "1")
      window.location.reload()
    }
  } catch (_error) {
    // No network or no server.
  } finally {
    checking = false
  }
}

socket.onOpen(() => {
  failures = 0
  sessionStorage.removeItem(reloadedKey)
  holdSentAt = 0
})
socket.onError(() => {
  failures += 1
  checkSession()
})

// The message list of the topics page. A scroll down in it asks the server to hold
// the list (the command in data-hold). The server then sets data-state to "held".
// When the list is live again, it shows its top. This is no phx-hook: the page has
// none.
const listId = "message-list"
// The time of the last `hold`. The browser sends the next one only after a change
// of data-state, or after this wait if the server ignored the event.
const holdRetryMs = 1000
let holdSentAt = 0

document.addEventListener("scroll", ({target}) => {
  if (target.id !== listId || target.dataset.state !== "live" || target.scrollTop <= 0) return
  if (Date.now() - holdSentAt < holdRetryMs) return
  holdSentAt = Date.now()
  liveSocket.execJS(target, target.dataset.hold)
}, {capture: true, passive: true})

new MutationObserver(records => {
  for (const {target, oldValue} of records) {
    if (target.id !== listId || target.dataset.state === oldValue) continue
    holdSentAt = 0
    if (target.dataset.state === "live") target.scrollTop = 0
  }
}).observe(document.body, {subtree: true, attributeFilter: ["data-state"], attributeOldValue: true})

// The highlight of the tree rows that got messages (the event "highlight" of the
// topics page). The duration is a little below the tree interval. A topic name is
// never a part of a selector: the rows are found by a comparison of data-tree-node.
const highlightMs = 900
const highlightColor = "#fcd34d"
// .tree-row element => the node that it showed when its animation started.
const highlighted = new WeakMap()

window.addEventListener("phx:highlight", ({detail: {nodes}}) => {
  const wanted = new Set(nodes)
  const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches
  // With reduced motion: one steady color, with no fade.
  const colors = [highlightColor, still ? highlightColor : "transparent"]
  for (const item of document.querySelectorAll("#topic-tree [data-tree-node]")) {
    const node = item.dataset.treeNode
    if (!wanted.has(node)) continue
    const row = item.querySelector(":scope > .tree-row")
    highlighted.get(row)?.animation.cancel()
    const animation = row.animate(colors.map(backgroundColor => ({backgroundColor})), highlightMs)
    highlighted.set(row, {node, animation})
  }
})

// LiveView can use a row again for an other node. Its highlight must stop then.
new MutationObserver(records => {
  for (const {target} of records) {
    const row = target.querySelector(":scope > .tree-row")
    const running = highlighted.get(row)
    if (running && running.node !== target.dataset.treeNode) running.animation.cancel()
  }
}).observe(document.body, {subtree: true, attributeFilter: ["data-tree-node"]})

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

