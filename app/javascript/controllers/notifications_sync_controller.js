// Reloads the navbar notification bell when a new in-app notification lands.
//
// Mirrors assessment_sync_controller's signal-element pattern: a per-user
// Turbo Stream replaces the hidden #notifications-sync-signal element; this
// controller observes that mutation and reloads the bell frame (re-fetching
// its `src`), so the unread badge updates live without a page reload.
//
// Usage (in the navbar, signed-in only):
//   <div data-controller="notifications-sync">
//     live_stream_from Live::NotificationsChannel, user
//     <div id="notifications-sync-signal" data-notifications-sync-target="signal" hidden></div>
//     <turbo-frame id="notification-bell" src="/notifications/bell" loading="lazy"></turbo-frame>
//   </div>

import BaseController from "controllers/base_controller"

export default class extends BaseController {
  static targets = ["signal"]
  // How long a signal waits on a load that never settles before it starts a fresh one.
  static values = { stuckAfter: { type: Number, default: 10000 } }

  connect() {
    super.connect()
    this.#observeSignal()
  }

  disconnect() {
    this._observer?.disconnect()
    clearTimeout(this._stuckTimer)
    this._waiting = false
    super.disconnect()
  }

  // private

  #observeSignal() {
    if (!this.hasSignalTarget) return

    this._observer = new MutationObserver(() => this.#reloadFrames())
    // Turbo Stream replace swaps the signal element itself, so watch the parent.
    this._observer.observe(this.signalTarget.parentElement, {
      childList: true,
      subtree: false
    })
  }

  #reloadFrames() {
    // Reload by id rather than via a frame target so the frame's `src` and
    // attributes survive the Turbo Stream replace untouched.
    const frame = document.getElementById("notification-bell")
    if (!frame) return

    if (frame.hasAttribute("complete")) {
      frame.reload()
    } else {
      this.#reloadOnceLoaded(frame)
    }
  }

  // A lazy frame's reload() during its first load cancels that load and starts
  // none, so the bell would keep its placeholder. Let the load settle, then
  // reload once however many signals arrived meanwhile.
  #reloadOnceLoaded(frame) {
    if (this._waiting) return
    this._waiting = true

    const settle = () => {
      if (!this._waiting) return
      this._waiting = false
      clearTimeout(this._stuckTimer)
      // A load stuck, failed, or only just started since we began waiting: an
      // eager frame starts a fresh load on reload() where a lazy one would not.
      if (!frame.hasAttribute("complete")) frame.loading = "eager"
      frame.reload()
    }

    this._stuckTimer = setTimeout(settle, this.stuckAfterValue)
    // Turbo marks the frame loaded in its own continuation of this promise;
    // the timeout lets that run first.
    frame.loaded.finally(() => setTimeout(settle))
  }
}
