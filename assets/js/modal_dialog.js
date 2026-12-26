// A dialog the server renders while it has something to ask (DESIGN.md
// section 7.16). It opens as a modal, leaves closing to the server, and gives
// focus back to where it was, or, once its primary button has done what it
// says, to what that brought (`data-next`).

const ModalDialog = {
  mounted() {
    this.opener = document.activeElement
    this.el.showModal()

    // Escape and a press on the backdrop ask the server to close it.
    this.el.addEventListener("cancel", (event) => {
      event.preventDefault()
      this.cancel()
    })
    // A browser may close it anyway on a second Escape.
    this.el.addEventListener("close", () => this.cancel())
    this.el.addEventListener("mousedown", (event) => {
      const box = this.el.getBoundingClientRect()
      const outside =
        event.clientX < box.left || event.clientX > box.right || event.clientY < box.top || event.clientY > box.bottom
      if (event.target === this.el && outside) this.cancel()
    })
    this.el.addEventListener("click", (event) => {
      if (event.target.closest(".ui-button--primary")) this.confirmed = true
    })
    // Escape here is the dialog's alone.
    this.el.addEventListener("keydown", (event) => {
      if (event.key === "Escape") event.stopPropagation()
    })
  },

  // It is still here, so what was confirmed didn't go through.
  updated() {
    this.confirmed = false
  },

  cancel() {
    this.pushEvent(this.el.dataset.cancel, {})
  },

  // Where focus was may be gone: a button that became a progress bar. Then
  // it stays with the filters if they are open, and else goes to the search.
  destroyed() {
    const next = this.confirmed && document.querySelector(this.el.dataset.next)
    if (next) return next.focus()

    const opener = this.opener
    const gone = !opener?.isConnected || opener === document.body
    const fallback = document.querySelector("#map-menu") ? "#map-menu-button" : "#search-input"
    const target = gone ? document.querySelector(fallback) : opener
    target?.focus()
  },
}

export default ModalDialog
