// Drives the calibration drill-in's bottom pane (person card / evidence
// wall / comparison drawer) as a Turbo Frame instead of a page navigation.
//
// Why: every pane link — a dot, a tab, a pin, an unpin, the wall's filters
// — differs from the current URL only by query string. Left as full-page
// links they scroll the room back to the top on every click, hiding the
// card or tab they just opened. Setting the frame's `src` swaps only the
// pane (no scroll), and `history.pushState` keeps the URL shareable and
// the Back button honest — the matrix-frame pattern the framework explorer
// and the assessment views already use.
//
// Example usage:
// <div data-controller="calibration-pane"
//      data-action="click->calibration-pane#navigate">
//   <a href="?person=…">…</a>
//   <turbo-frame id="calibration-bottom-pane"
//                data-calibration-pane-target="frame">…</turbo-frame>
// </div>

import BaseController from "controllers/base_controller"

// The session log panel's open/closed key. Opening or closing it moves
// history without changing what the pane shows.
const LOG_PANEL_KEY = "activity"
// Keys a popstate can change without the pane needing a reload: the log
// panel's, and the grid's rater filter, which it sets in place.
const NOT_THE_PANES = [ LOG_PANEL_KEY, "rater" ]
const LOAD_FAILURES = [ "turbo:fetch-request-error", "turbo:before-fetch-response", "turbo:frame-missing" ]

export default class extends BaseController {
  static targets = ["frame"]

  connect() {
    super.connect()
    this.shown = this.#paneKey(new URL(window.location.href))
    this.onPopState = () => {
      const url = new URL(window.location.href)
      if (this.#paneKey(url) !== this.shown) this.#load(url, { push: false })
    }
    // A pane that failed to load is reloaded by the next popstate.
    this.onLoadFailed = (event) => {
      if (!this.hasFrameTarget || !this.frameTarget.contains(event.target)) return
      const { request, fetchResponse } = event.detail
      if (fetchResponse && fetchResponse.succeeded && fetchResponse.isHTML) return
      const response = event.detail.response ?? fetchResponse?.response
      // A redirect hides the URL the pane asked for, so assume it was this one.
      const failed = request?.url ?? (response?.redirected ? null : response?.url)
      if (failed && this.#paneKey(new URL(failed, location.href)) !== this.shown) return
      this.shown = null
    }
    window.addEventListener("popstate", this.onPopState)
    LOAD_FAILURES.forEach(name => this.element.addEventListener(name, this.onLoadFailed))
  }

  disconnect() {
    window.removeEventListener("popstate", this.onPopState)
    LOAD_FAILURES.forEach(name => this.element.removeEventListener(name, this.onLoadFailed))
  }

  // Delegated: any click inside the drill-in. Only links to THIS page
  // (same pathname, different query) are pane navigations — the back link,
  // the navbar, and any future off-page link fall through untouched.
  navigate(event) {
    if (event.defaultPrevented || event.metaKey || event.ctrlKey || event.shiftKey) return

    const link = event.target.closest("a[href]")
    if (!link || !this.hasFrameTarget) return
    if (link.dataset.paneNavigate === "false" || link.target === "_blank") return

    const url = new URL(link.href, window.location.origin)
    if (url.pathname !== window.location.pathname) return

    // Links rendered outside the frame (the grid's dots) freeze at page-load
    // state, so their pins and wall filters would be stale. Links inside the
    // frame own that state exactly — including an unpin that empties it — so
    // only the opted-in ones get the live values merged back in.
    if (link.dataset.paneKeepState === "true") this.#keepState(url)
    this.#keepGridState(url)

    event.preventDefault()
    this.#load(url)
  }

  // Rewrites a full-page form's carried state (the ⚑ flag form lives
  // outside the frame, so its hidden fields go stale the same way).
  // The sweep covers the SERVER-rendered fields too (they carry the same
  // marker) — appending without removing would let a value the room
  // cleared in the frame ride along and come back on the redirect.
  stampState(event) {
    const form = event.target
    form.querySelectorAll("[data-pane-state='true']").forEach(field => field.remove())

    const current = new URL(window.location.href)
    const carried = [
      ...current.searchParams.getAll("pins[]").map(value => [ "pins[]", value ]),
      ...[ "person", "person_level", "view", "wall_level", "wall_valence", "wall_rater", "rater" ]
        .filter(key => current.searchParams.get(key))
        .map(key => [ key, current.searchParams.get(key) ])
    ]
    carried.forEach(([ name, value ]) => {
      const field = document.createElement("input")
      field.type = "hidden"
      field.name = name
      field.value = value
      field.dataset.paneState = "true"
      form.appendChild(field)
    })
  }

  // The wall's filter form is a GET whose values belong in the same URL.
  submitFilters(event) {
    if (!this.hasFrameTarget) return

    event.preventDefault()
    const form = event.target
    const params = new URLSearchParams()
    for (const [key, value] of new FormData(form)) {
      if (value !== "") params.append(key, value)
    }
    const url = new URL(form.action, window.location.origin)
    url.search = params.toString()
    this.#keepGridState(url)
    this.#load(url)
  }

  // private

  // Everything the link does NOT own: the pins, the open wall and its
  // filters. `person` (and the focus that belongs to it) is deliberately
  // excluded — the dot owns it (opening one IS "inspect this person").
  // `view` IS carried now: the inspector lives in the drawer, so opening
  // a person must not close the wall the room was reading.
  #keepState(url) {
    const live = new URL(window.location.href).searchParams

    url.searchParams.delete("pins[]")
    live.getAll("pins[]").forEach(id => url.searchParams.append("pins[]", id))

    // `activity` (the log panel's open/closed state) is the pane
    // controller's, not the link's — carry it so a shared drill-in URL
    // keeps the panel as the room left it.
    for (const key of [ "view", "wall_level", "wall_valence", "wall_rater", LOG_PANEL_KEY ]) {
      url.searchParams.delete(key)
      if (live.get(key)) url.searchParams.set(key, live.get(key))
    }
  }

  // The grid's own state — the rater filter — belongs to the grid, which
  // sits outside the frame and changes without a request, so EVERY pane
  // URL takes it from the live one; no link can know it.
  #keepGridState(url) {
    const rater = new URL(window.location.href).searchParams.get("rater")
    url.searchParams.delete("rater")
    if (rater) url.searchParams.set("rater", rater)
  }

  #paneKey(url) {
    const params = new URLSearchParams(url.search)
    NOT_THE_PANES.forEach(key => params.delete(key))
    return `${url.pathname}?${params}`
  }

  #load(url, { push = true } = {}) {
    this.shown = this.#paneKey(url)
    this.frameTarget.src = `${url.pathname}${url.search}`
    if (push) history.pushState({}, "", url)
  }
}
