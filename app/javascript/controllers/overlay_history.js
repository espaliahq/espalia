// Turbo restores a page from the URL of the entry Back lands on, read in its
// own popstate listener. application.js imports this module before Turbo, so
// this listener runs first and can give that entry a newer URL: the one the
// activity overlay's entry ended on.
let pending = null

export function carryUrlOnBack(restorationIdentifier, urlFor) {
  pending = restorationIdentifier ? { restorationIdentifier, urlFor } : null
}

window.addEventListener("popstate", (event) => {
  const carry = pending
  pending = null
  if (carry?.restorationIdentifier !== event.state?.turbo?.restorationIdentifier) return

  const url = carry.urlFor()
  if (url && url.pathname === window.location.pathname) window.history.replaceState(window.history.state, "", url)
})
