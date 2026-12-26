// The search box and its results (the column at the map's top left): the
// keyboard side of an ARIA combobox. The field keeps focus while the arrow
// keys point at a result, so the hook marks that one itself.

const OPTIONS = "#search-options [role=option]"

const SearchBox = {
  mounted() {
    this.activeId = null
    this.listed = ""

    this.el.addEventListener("keydown", (event) => this.handleKey(event))
    // Pressing a result or the clear button leaves focus in the field.
    this.el.addEventListener("mousedown", (event) => {
      if (event.target.closest("[role=option], #search-clear")) event.preventDefault()
    })
    this.el.addEventListener("click", (event) => this.handleClick(event))
    // What was pointed at belongs to the text before.
    this.el.addEventListener("input", () => {
      this.activeId = null
      this.mark()
    })

    // Focusing the box selects its text, so typing starts over. The mouse
    // button coming up would otherwise drop the selection again.
    this.el.addEventListener("focusin", (event) => {
      if (event.target !== this.input()) return
      this.justFocused = true
      event.target.select()
    })
    this.el.addEventListener("mouseup", (event) => {
      if (this.justFocused && event.target === this.input()) event.preventDefault()
      this.justFocused = false
    })
    // Tabbing out of the column closes the results.
    this.el.addEventListener("focusout", (event) => {
      const next = event.relatedTarget
      if (next && !this.el.contains(next) && this.open()) this.close()
    })

    // A picked result takes focus off the field, so a phone's keyboard goes.
    this.handleEvent("search-picked", () => {
      if (document.activeElement === this.input()) this.input().blur()
    })

    // How much of the window the on-screen keyboard covers, so the results
    // end above it.
    this.measureKeyboard = () => {
      const view = window.visualViewport
      const covered = Math.max(0, window.innerHeight - view.height - view.offsetTop)
      document.documentElement.style.setProperty("--tm-keyboard", `${Math.round(covered)}px`)
    }
    window.visualViewport?.addEventListener("resize", this.measureKeyboard)
    window.visualViewport?.addEventListener("scroll", this.measureKeyboard)

    // The server closes Filters on Escape; the focus goes to their button.
    this.escapeFilters = (event) => {
      if (event.key !== "Escape" || document.querySelector("#add-dialog")) return
      if (this.el.querySelector("#map-menu")) this.el.querySelector("#map-menu-button").focus()
    }
    window.addEventListener("keydown", this.escapeFilters)
  },

  // The server's patches drop the attributes set here.
  updated() {
    const listed = this.options()
      .map((option) => option.id)
      .join(" ")
    if (listed !== this.listed) this.activeId = null
    this.listed = listed
    this.mark()
  },

  destroyed() {
    window.removeEventListener("keydown", this.escapeFilters)
    window.visualViewport?.removeEventListener("resize", this.measureKeyboard)
    window.visualViewport?.removeEventListener("scroll", this.measureKeyboard)
    document.documentElement.style.removeProperty("--tm-keyboard")
  },

  input() {
    return this.el.querySelector("#search-input")
  },

  open() {
    return Boolean(this.el.querySelector("#search-results"))
  },

  // Typed text is searched for a moment later, and that moment may come after
  // the results are closed: said along with it, it doesn't open them again.
  close() {
    this.pushEvent("close-search", this.typed())
  },

  typed() {
    return {search: {query: this.input().value}}
  },

  options() {
    return [...this.el.querySelectorAll(OPTIONS)]
  },

  handleKey(event) {
    if (event.isComposing) return

    if (event.key === "Escape" && this.open()) {
      // The map's own Escape leaves alone what was dealt with here.
      event.preventDefault()
      this.activeId = null
      // Giving the field focus opens the results, so it goes first.
      this.input().focus()
      this.close()
      return
    }

    if (event.target !== this.input()) return

    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault()
      if (!this.open()) return this.pushEvent("open-search", {})
      this.move(event.key === "ArrowDown" ? 1 : -1)
    } else if (event.key === "Enter") {
      // With nothing pointed at, the first result of what is typed is taken.
      // Sent from here: after submitting a form LiveView gives the field its
      // focus back, which would open the results again.
      event.preventDefault()
      const active = this.open() && this.activeId && document.getElementById(this.activeId)
      if (active) active.click()
      else this.pushEvent("search-first", this.typed())
    }
  },

  handleClick(event) {
    const input = this.input()
    if (event.target.closest("#search-clear")) {
      // The server doesn't overwrite a field that has focus.
      input.value = ""
      input.focus()
    } else if (event.target === input && !this.open()) {
      this.pushEvent("open-search", {})
    }
  },

  move(step) {
    // Results that are about to be replaced can't be pointed at.
    if (this.el.querySelector("#search-results").dataset.query !== this.input().value) return

    const options = this.options()
    if (options.length === 0) return

    const at = options.findIndex((option) => option.id === this.activeId)
    const next = at < 0 ? (step > 0 ? 0 : options.length - 1) : (at + step + options.length) % options.length
    this.activeId = options[next].id
    this.listed = options.map((option) => option.id).join(" ")
    this.mark()
    options[next].scrollIntoView({block: "nearest"})
  },

  mark() {
    let found = false
    this.options().forEach((option) => {
      const active = option.id === this.activeId
      found ||= active
      option.setAttribute("aria-selected", String(active))
    })
    if (!found) this.activeId = null

    if (this.activeId) this.input().setAttribute("aria-activedescendant", this.activeId)
    else this.input().removeAttribute("aria-activedescendant")
  },
}

export default SearchBox
