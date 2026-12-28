// Sends one chosen date with whichever form inside it is submitted: each
// form carries a hidden `effective_on`, set to today on the server, and this
// copies the date field into it as the form goes.
//
// <div data-controller="effective-date" data-action="submit->effective-date#stamp">
//   <input type="date" data-effective-date-target="date">
//   <form>… <input type="hidden" name="effective_on"> …</form>
//   <a href="…?on=…" data-action="effective-date#carry">…</a>
// </div>
//
// A link that opens a dated step carries the date in its `on` param instead.
// A frame marked data-effective-date-target="frame" loads again from its
// data-url for the new date, as some choices depend on the day, keeping the
// choice made in its select when the new day still offers it. It waits for
// typing to pause, so a year typed digit by digit loads it once.
// With no date field drawn, or on a form marked data-effective-date-skip,
// which carries its own date, the form goes with the date it already holds.

import BaseController from "controllers/base_controller"
import { useDebounce } from "stimulus-use"

export default class extends BaseController {
  static targets = ["date", "frame"]
  static debounces = ["reframe"]

  connect() {
    super.connect()
    useDebounce(this, { wait: 250 })
  }

  // The date field sits outside every form, so no form checks it on submit.
  stamp(event) {
    if (!this.hasDateTarget || "effectiveDateSkip" in event.target.dataset) return
    if (!this.dateTarget.reportValidity()) {
      event.preventDefault()
      return
    }
    const field = event.target.querySelector("input[name='effective_on']")
    if (field) field.value = this.dateTarget.value
  }

  carry(event) {
    const url = new URL(event.currentTarget.href)
    url.searchParams.set("on", this.dateTarget.value)
    event.currentTarget.href = url.toString()
  }

  reframe() {
    if (!this.hasFrameTarget || !this.dateTarget.checkValidity()) return
    const url = new URL(this.frameTarget.dataset.url, window.location.origin)
    url.searchParams.set("on", this.dateTarget.value)
    const picked = this.frameTarget.querySelector("select")?.selectedOptions[0]
    if (picked && !picked.disabled) url.searchParams.set("chosen", picked.value || "top")
    this.frameTarget.src = url.pathname + url.search
  }
}
