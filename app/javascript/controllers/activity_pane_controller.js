// Activity pane controller for the assessment view's right-hand sidebar.
//
// Owns the open/closed state of the activity pane (lg+ inline,
// below-lg fixed overlay), the persistence cookie
// (`assessment_activity_pane_open`), the `?activity=open|closed`
// URL param (the key is a value; `Kit::SidePanel` sets its own), and the data-pane-state attribute the CSS keys off.
// Uses stimulus-use's `useTransition` for the fade and
// `useClickOutside` (mobile only) so tapping the matrix dismisses the
// pane like the scoring sidebar does.
//
// Mirrors the framework-explorer's context_pane pattern (popstate
// re-hydration, no-pushState-on-connect) and the panel controller's
// open/close lifecycle, but lives on the page wrapper so trigger
// buttons inside the matrix turbo-frame (cousins of the pane element)
// can drive the toggle via a single Stimulus action listener.
//
// Example markup on the page wrapper:
//   <div data-controller="activity-pane">
//     <button data-action="click->activity-pane#toggle">Activity</button>
//     ...
//     <aside id="assessment-activity-pane" data-activity-pane-target="pane">
//       <turbo-frame id="assessment-activity"></turbo-frame>
//     </aside>
//   </div>

import BaseController from "controllers/base_controller"
import { useClickOutside, useTransition } from "stimulus-use"
import { somethingElseIsOpen } from "controllers/overlay_guard"

const COOKIE_MAX_AGE_SECONDS = 60 * 60 * 24 * 365
const MOBILE_BREAKPOINT = 1024
// Gap kept between the fitted pane's bottom and the viewport's.
const FIT_BOTTOM_GAP_PX = 16
// Marks the history entry the overlay pushed. Holds the URL key, so two
// panes on one page don't take each other's entries.
const HISTORY_KEY = "sidePanelOverlay"

// Opacity only: translating the pane off-screen during enter would push it
// out of the viewport and delay the lazy turbo-frame's IntersectionObserver
// fetch, racing with clicks on the filter chips the moment it opens.
const FADE = {
  enterActive: "transition-opacity duration-150 ease-out",
  enterFrom: "opacity-0",
  enterTo: "opacity-100",
  leaveActive: "transition-opacity duration-100 ease-in",
  leaveFrom: "opacity-100",
  leaveTo: "opacity-0"
}
const FADE_CLASSES = Object.values(FADE).join(" ").split(" ")

let refocusAfterRender = null
let refocusExpiry = null
document.addEventListener("turbo:render", () => {
  const findTarget = refocusAfterRender
  refocusAfterRender = null
  if (findTarget && document.activeElement === document.body) findTarget()?.focus({ preventScroll: true })
})

export default class extends BaseController {
  static targets = ["pane", "toggle"]
  // Each surface keeps its own open/closed preference — a room that runs
  // the calibration log open shouldn't force the assessment sidebar open —
  // and its own first-visit default (a page whose point IS the feed opens
  // it; one where the feed is a companion doesn't).
  static values = {
    cookie: { type: String, default: "assessment_activity_pane_open" },
    defaultState: { type: String, default: "closed" },
    // The query parameter that carries the state, so two surfaces' links
    // don't open each other's pane.
    urlKey: { type: String, default: "activity" },
    // Below lg, a tap outside closes the pane. Off for a pane that stacks
    // under the page instead of overlaying it, where the tap is on the page.
    dismissOutside: { type: Boolean, default: true },
    // lg+ only: cap the pane's height at what is left below its own top.
    // The pane is sticky under a header that grows, shrinks and scrolls
    // away, and until it sticks it sits lower than its sticky offset, so
    // no CSS height can keep its bottom (and the feed's last entries) on
    // screen in every position.
    fitViewport: { type: Boolean, default: false },
    // Set by `Kit::SidePanel`. Beside the page the pane adds no history
    // entries; below lg its overlay acts as a screen of its own: Back and
    // Escape close it, and focus moves in. Off, each toggle pushes an entry,
    // as the calibration log panes still expect until they move onto the Kit.
    screen: { type: Boolean, default: false },
    // Below lg, start closed unless the URL or cookie chose, and close when a
    // link outside the overlay leaves the page. The page renders the pane
    // hidden there (max-lg:hidden) until connect decides.
    closedWhenNarrow: { type: Boolean, default: false }
  }

  #leaving = false
  #wanted = null
  #fading = false
  #visitFromPane = false

  connect() {
    super.connect()
    const initialState = this.#computeInitialState()

    // Turbo's snapshot of a page left mid-fade keeps that fade's classes.
    this.paneTarget.classList.remove(...FADE_CLASSES)
    if (this.closedWhenNarrowValue) this.#settleNarrowStart(initialState)
    useTransition(this, { element: this.paneTarget, ...FADE, hiddenClass: "hidden", transitioned: initialState === "open" })

    useClickOutside(this, { element: this.paneTarget })

    this.#applyMetadata(initialState)

    this.onPopState = (event) => this.#applyFromHistory(event.state)
    window.addEventListener("popstate", this.onPopState)
    this.onBeforeVisit = () => {
      const leaving = this.#closesForVisit()
      this.#visitFromPane = false
      if (leaving) this.#closeForVisit()
      else this.#stampOwnEntry()
    }
    document.addEventListener("turbo:before-visit", this.onBeforeVisit)
    // A visit the pane starts, such as a change back, comes back to it open.
    this.onTurboStart = (event) => { this.#visitFromPane = this.paneTarget.contains(event.target) }
    document.addEventListener("turbo:click", this.onTurboStart)
    document.addEventListener("turbo:submit-start", this.onTurboStart)
    // A link or form Turbo doesn't drive loads the next page in full.
    this.onPageHide = () => { if (this.#closesForVisit()) this.#writeCookie("closed") }
    window.addEventListener("pagehide", this.onPageHide)

    this.narrowQuery = window.matchMedia(`(width < ${MOBILE_BREAKPOINT}px)`)
    this.onNarrowChange = () => this.#followBreakpoint()
    this.narrowQuery.addEventListener("change", this.onNarrowChange)

    if (this.fitViewportValue) this.#observeViewport()

    // A page that opens with the overlay up needs the entry Back closes it with.
    if (initialState === "open" && this.#actsAsScreen() && !this.#onOwnEntry()) {
      this.#recordInHistory("open", true)
    }
  }

  disconnect() {
    window.removeEventListener("popstate", this.onPopState)
    document.removeEventListener("turbo:before-visit", this.onBeforeVisit)
    window.removeEventListener("pagehide", this.onPageHide)
    document.removeEventListener("turbo:click", this.onTurboStart)
    document.removeEventListener("turbo:submit-start", this.onTurboStart)
    this.narrowQuery.removeEventListener("change", this.onNarrowChange)
    this.#unobserveViewport()
    this.#wanted = null
    super.disconnect()
  }

  toggle() {
    const next = this.#visualState() === "open" ? "closed" : "open"
    this.#commit(next)
  }

  open() {
    this.#commit("open")
  }

  close() {
    this.#commit("closed")
  }

  // Bound to Escape on the window, in the capture phase so it looks before a
  // menu's own Escape closes it. Only the overlay answers, and it gives way
  // to a modal or menu open on top, which Escape closes first.
  escape() {
    if (!this.#actsAsScreen() || this.#visualState() !== "open" || somethingElseIsOpen()) return
    this.#commit("closed")
  }

  // A toggle a frame re-renders arrives with the server's aria-expanded.
  toggleTargetConnected(toggle) {
    toggle.setAttribute("aria-expanded", this.#visualState() === "open" ? "true" : "false")
  }

  // Fired by useClickOutside on every outside click. We only act on
  // mobile — on lg+ the pane sits inline alongside the matrix, so
  // clicking the matrix should not close it. Toggle-button clicks
  // are also "outside" the pane element; ignore them so tapping the
  // toggle to open doesn't immediately re-close.
  clickOutside(event) {
    if (!this.dismissOutsideValue) return
    if (window.innerWidth >= MOBILE_BREAKPOINT) return
    if (this.#visualState() !== "open") return
    if (somethingElseIsOpen()) return
    if (event.target.closest("[data-action*='activity-pane#toggle']")) return
    if (this.closedWhenNarrowValue) {
      // A jump within the page pushes an entry of its own, which a step back would race.
      if (this.#jumpsWithinPage(event.target)) {
        if (event.type === "click") this.#closeForVisit()
        return
      }
      // Leaving the page closes it (turbo:before-visit, pagehide); a tap that
      // stays, such as a form answered in place, leaves it be.
      if (this.#mayNavigate(event.target)) return
    }
    this.#commit("closed")
  }

  // private

  // Reads URL → cookie → default. Used on connect AND on popstate.
  #computeInitialState() {
    const choice = this.#viewerChoice()
    if (choice) return choice

    if (this.closedWhenNarrowValue && window.innerWidth < MOBILE_BREAKPOINT) return "closed"
    return this.defaultStateValue === "open" ? "open" : "closed"
  }

  #viewerChoice() {
    const fromUrl = new URL(window.location.href).searchParams.get(this.urlKeyValue)
    return [ fromUrl, this.#readCookie() ].find((state) => state === "open" || state === "closed")
  }

  #jumpsWithinPage(target) {
    const link = target.closest("a[href]")
    if (!link || link.getAttribute("href") === "#") return false
    const withoutHash = (href) => href.split("#")[0]
    return new URL(link.href).hash !== "" && withoutHash(link.href) === withoutHash(window.location.href)
  }

  #closesForVisit() {
    return this.closedWhenNarrowValue && !this.#visitFromPane && this.#actsAsScreen() && this.#visualState() === "open"
  }

  #mayNavigate(target) {
    if (target.closest("a[href]")) return true
    const submitter = target.closest("button, input[type='submit'], input[type='image']")
    return Boolean(submitter?.form) && (submitter.type === "submit" || submitter.type === "image")
  }

  // Closing the usual way steps back off the overlay's entry, which would race
  // the navigation Turbo is starting. So close in place and turn the entry into
  // a closed one Turbo can restore, so Back finds the page as the viewer left
  // it. That leaves two closed entries for this page; taking one off would need
  // the same racing step back. turbo:before-visit comes before Turbo's push.
  #closeForVisit() {
    this.#animate("closed")
    this.#applyMetadata("closed")
    this.#writeCookie("closed")
    const closed = this.#urlWith("closed")
    if (this.#onOwnEntry() && window.Turbo?.session?.history) {
      const { history } = window.Turbo.session
      history.replace(closed, history.restorationIdentifier)
    } else {
      const { [HISTORY_KEY]: _ownEntry, ...state } = window.history.state ?? {}
      window.history.replaceState(state, "", closed)
    }
  }

  // The server can't see the width, so it renders an open pane hidden below
  // lg; once the state is known, `hidden` alone says whether it shows.
  #settleNarrowStart(state) {
    this.paneTarget.classList.toggle("hidden", state !== "open")
    this.paneTarget.classList.remove("max-lg:hidden")
  }

  #visualState() {
    if (!this.hasPaneTarget) return "closed"
    return this.paneTarget.dataset.paneState === "open" ? "open" : "closed"
  }

  // Animates to `state`, persists to cookie, and records it in the URL — the
  // user-driven path. Initial connect and popstate bypass this.
  #commit(state) {
    const screen = this.#actsAsScreen()
    const focusWasInside = this.paneTarget.contains(document.activeElement)
    this.#animate(state)
    this.#applyMetadata(state)
    this.#writeCookie(state)
    if (state === "open") this.#revealStackedPane()
    if (!this.screenValue) {
      this.#pushBrowserUrl(state)
      return
    }
    this.#recordInHistory(state, screen)
    if (state === "open") {
      if (screen) this.#focusAcrossRestore(this.#currentPane())
    } else if (screen) {
      const pane = this.#currentPane()
      this.#focusAcrossRestore(() => this.#visibleToggleAround(pane()))
    } else if (focusWasInside) {
      this.#focusToggle()
    }
  }

  // Below lg the overlay covers the page like a screen of its own, so opening
  // it adds a history entry and Back closes it; closing it any other way
  // takes that entry back off. Beside the page on lg+, the URL changes in
  // place and Back leaves the page.
  //
  // The entry the overlay leaves behind is marked closed, so Back lands on a
  // URL that says so. A Back we queued is asynchronous: until it lands, the
  // popstate it fires settles history (see #applyFromHistory).
  #recordInHistory(state, screen) {
    if (this.#leaving) return
    const ownEntry = this.#onOwnEntry()
    if (screen && state === "open" && !ownEntry) {
      window.history.replaceState(window.history.state, "", this.#urlWith("closed"))
      window.history.pushState({ [HISTORY_KEY]: this.urlKeyValue }, "", this.#urlWith("open"))
    } else if (state === "closed" && ownEntry) {
      this.#leaving = true
      window.history.back()
    } else {
      window.history.replaceState(window.history.state, "", this.#urlWith(state))
    }
  }

  // An open pane changes shape when the window crosses lg. Narrowing turns it
  // into the overlay, which needs the entry Back closes it with; widening sets
  // it beside the page, where that entry no longer belongs.
  #followBreakpoint() {
    if (this.closedWhenNarrowValue && !this.#viewerChoice()) {
      const state = this.#computeInitialState()
      if (state !== this.#visualState()) {
        this.#animate(state)
        this.#applyMetadata(state)
      }
      return
    }
    if (this.#visualState() !== "open") return
    if (this.#actsAsScreen()) {
      this.#recordInHistory("open", true)
    } else if (this.#onOwnEntry()) {
      this.#stepOffOverlayEntry()
    }
  }

  #onOwnEntry() {
    return window.history.state?.[HISTORY_KEY] === this.urlKeyValue
  }

  // Turbo restores a page only from an entry it stamped. Leaving from the
  // overlay's own entry would bring Back to a page Turbo never restores, with
  // the next page still on screen, so stamp it the way Turbo stamps its own.
  // Turbo's stamp replaces the whole state, so the marker goes back on after.
  #stampOwnEntry() {
    if (!this.#onOwnEntry()) return
    window.Turbo?.session?.history?.replace(new URL(window.location.href))
    window.history.replaceState({ ...window.history.state, [HISTORY_KEY]: this.urlKeyValue }, "")
  }

  #actsAsScreen() {
    return this.screenValue && this.dismissOutsideValue && window.innerWidth < MOBILE_BREAKPOINT
  }

  #focusToggle() {
    const toggle = this.toggleTargets.find((candidate) => candidate.offsetParent !== null)
    toggle?.focus({ preventScroll: true })
  }

  // A render can replace this controller's element and the pane with it,
  // so these look the pane up afresh and work out from it.
  #currentPane() {
    const { id } = this.paneTarget
    const pane = this.paneTarget
    return () => (id ? document.getElementById(id) : pane)
  }

  #visibleToggleAround(pane) {
    const root = pane?.closest(`[data-controller~="${this.identifier}"]`)
    const toggles = root?.querySelectorAll(`[data-${this.identifier}-target~="toggle"]`) ?? []
    return [...toggles].find((candidate) => candidate.offsetParent !== null)
  }

  // Turbo answers Back and Forward with a restoration visit whose render
  // drops focus and can replace this controller, so the target is found
  // again once the render ends.
  #focusAcrossRestore(findTarget) {
    findTarget()?.focus({ preventScroll: true })
    refocusAfterRender = findTarget
    clearTimeout(refocusExpiry)
    refocusExpiry = setTimeout(() => { refocusAfterRender = null }, 5000)
  }

  // A pane that stacks under the page opens below the fold on a phone, where
  // the tap that opened it would otherwise seem to do nothing.
  #revealStackedPane() {
    if (this.dismissOutsideValue || window.innerWidth >= MOBILE_BREAKPOINT) return
    requestAnimationFrame(() => this.paneTarget.scrollIntoView({ block: "start" }))
  }

  // Back and Forward change the URL without remounting the controller. The
  // overlay's own entry means open; any other entry says what it holds in
  // the URL, and one that says nothing leaves the pane as it is.
  // Turbo's popstate listener runs first and stamps its own state over an
  // entry it finds without one, so the marker survives only in the event and
  // goes back on the entry for the close that will take it back.
  #applyFromHistory(poppedState) {
    if (this.#leaving) {
      this.#leaving = false
      // Reopened while our Back was on its way: record it afresh.
      if (this.#visualState() === "open") this.#recordInHistory("open", this.#actsAsScreen())
      return
    }
    const fromUrl = new URL(window.location.href).searchParams.get(this.urlKeyValue)
    const ownEntry = poppedState?.[HISTORY_KEY] === this.urlKeyValue
    if (ownEntry && this.#actsAsScreen() && !this.#onOwnEntry()) {
      window.history.replaceState({ ...window.history.state, [HISTORY_KEY]: this.urlKeyValue }, "")
    }
    const state = ownEntry ? "open" : fromUrl
    if ((state === "open" || state === "closed") && state !== this.#visualState()) {
      this.#animate(state)
      this.#applyMetadata(state)
      this.#writeCookie(state)
      const pane = this.#currentPane()
      if (state === "closed" && this.screenValue) this.#focusAcrossRestore(() => this.#visibleToggleAround(pane()))
      if (state === "open" && this.#actsAsScreen()) this.#focusAcrossRestore(pane)
    }
    // Forward can return to the entry a widening stepped off.
    if (ownEntry && !this.#actsAsScreen()) this.#stepOffOverlayEntry()
  }

  // The overlay's entry means nothing beside the page: Back from it would only
  // land on the same page. Step off it and keep the pane open on the entry below.
  #stepOffOverlayEntry() {
    if (this.#leaving) return
    this.#leaving = true
    window.history.back()
  }

  // One fade at a time: stimulus-use's leave() hides the pane only when its
  // fade ends, which would hide a pane reopened in the meantime.
  #animate(state) {
    this.#wanted = state
    if (state === "open") this.#scheduleFit()
    if (!this.#fading) this.#fadeToWanted()
  }

  async #fadeToWanted() {
    this.#fading = true
    try {
      while (this.#wanted && this.transitioned !== (this.#wanted === "open")) {
        await (this.#wanted === "open" ? this.enter() : this.leave())
      }
    } finally {
      this.#fading = false
    }
    // A fade-out clears the inline height only once it ends.
    this.#scheduleFit()
  }

  #observeViewport() {
    this.onViewportChange = () => this.#scheduleFit()
    window.addEventListener("scroll", this.onViewportChange, { passive: true })
    window.addEventListener("resize", this.onViewportChange)
    // The header can change height without a scroll (a frame re-render).
    this.bodyResizeObserver = new ResizeObserver(this.onViewportChange)
    this.bodyResizeObserver.observe(document.body)
    this.#scheduleFit()
  }

  #unobserveViewport() {
    if (!this.onViewportChange) return
    window.removeEventListener("scroll", this.onViewportChange)
    window.removeEventListener("resize", this.onViewportChange)
    this.bodyResizeObserver.disconnect()
    if (this.fitFrame) cancelAnimationFrame(this.fitFrame)
    this.fitFrame = null
    this.onViewportChange = null
  }

  #scheduleFit() {
    if (!this.fitViewportValue || this.fitFrame) return
    this.fitFrame = requestAnimationFrame(() => {
      this.fitFrame = null
      this.#fit()
    })
  }

  #fit() {
    if (!this.hasPaneTarget) return
    const pane = this.paneTarget
    if (window.innerWidth < MOBILE_BREAKPOINT || this.#visualState() !== "open") {
      pane.style.maxHeight = ""
      return
    }
    const room = window.innerHeight - pane.getBoundingClientRect().top - FIT_BOTTOM_GAP_PX
    // No floor: a taller pane would put its end back below the fold, where
    // overscroll-contain stops the wheel from scrolling the page to reach it.
    pane.style.maxHeight = `${Math.max(0, Math.floor(room))}px`
  }

  #applyMetadata(state) {
    if (this.hasPaneTarget) this.paneTarget.dataset.paneState = state
    this.toggleTargets.forEach((toggle) => {
      toggle.setAttribute("aria-expanded", state === "open" ? "true" : "false")
    })
  }

  #urlWith(state) {
    const url = new URL(window.location.href)
    url.searchParams.set(this.urlKeyValue, state)
    return url
  }

  #pushBrowserUrl(state) {
    const url = this.#urlWith(state)
    if (url.toString() !== window.location.href) window.history.pushState({}, "", url)
  }

  #readCookie() {
    const match = document.cookie.match(new RegExp("(?:^|; )" + this.cookieValue + "=([^;]+)"))
    return match ? decodeURIComponent(match[1]) : null
  }

  #writeCookie(value) {
    document.cookie =
      `${this.cookieValue}=${encodeURIComponent(value)}; ` +
      `path=/; max-age=${COOKIE_MAX_AGE_SECONDS}; SameSite=Lax`
  }
}
