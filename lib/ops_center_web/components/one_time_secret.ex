defmodule OpsCenterWeb.OneTimeSecret do
  @moduledoc """
  A card for a secret that is shown exactly once (a new API key, the backup
  codes of the second factor). B-5400.

    * Copy puts the value on the clipboard and says whether that worked.
    * Download (optional) saves the value as a text file. It is a plain link
      with a `data:` URL, so it does not depend on the hook.
    * Dismissing is a form with a required "I have stored it" checkbox. The
      LiveView must check `"stored" => "true"` in the event as well.
    * While the card is on the page, leaving the page asks first.

  Texts are drafts for the owner's review.
  """
  use OpsCenterWeb, :html

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :values, :list, required: true, doc: "the secret, as one or more strings"
  attr :hint, :string, required: true, doc: "what to do with it, in one sentence"
  attr :dismiss, :string, required: true, doc: "the event sent with the acknowledgement"
  attr :download, :string, default: nil, doc: "file name; nil for no download link"

  def card(assigns) do
    assigns = assign(assigns, :text, Enum.join(assigns.values, "\n"))

    ~H"""
    <div
      id={@id}
      phx-hook=".OneTimeSecret"
      data-leave-message="This is shown only once. Leave the page without storing it?"
      class="mb-4 cyber-card border-success/30"
    >
      <div class="px-4 py-2 border-b border-success/20 bg-success/[0.05]">
        <span class="text-[0.55rem] text-success/60 tracking-widest uppercase">{@title}</span>
      </div>

      <div class="px-4 py-4 space-y-3">
        <p class="text-xs text-warning">{@hint}</p>

        <div
          id={"#{@id}-value"}
          class={[
            "font-mono text-xs bg-base-300/50 px-3 py-2 rounded border border-primary/10 select-all",
            if(length(@values) > 1,
              do: "grid grid-cols-2 gap-1 text-center tracking-widest",
              else: "break-all"
            )
          ]}
        >
          <span :for={value <- @values} data-secret>{value}</span>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <button type="button" id={"#{@id}-copy"} data-copy class="btn btn-xs btn-ghost text-primary">
            <.icon name="hero-clipboard-document" class="size-4" /> Copy
          </button>
          <a
            :if={@download}
            id={"#{@id}-download"}
            download={@download}
            href={"data:text/plain;charset=utf-8," <> URI.encode(@text <> "\n", &URI.char_unreserved?/1)}
            class="btn btn-xs btn-ghost text-primary"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" /> Download
          </a>
          <span
            id={"#{@id}-status"}
            role="status"
            aria-live="polite"
            phx-update="ignore"
            class="text-xs text-success"
          ></span>
        </div>

        <form id={"#{@id}-form"} phx-submit={@dismiss} class="flex flex-wrap items-center gap-3 pt-1">
          <label class="flex items-center gap-2 text-xs text-base-content/70">
            <input type="checkbox" name="stored" value="true" class="checkbox checkbox-xs" required />
            I have stored it. It will not be shown again.
          </label>
          <button type="submit" class="btn btn-xs btn-primary">Done</button>
        </form>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".OneTimeSecret">
      export default {
        mounted() {
          const status = this.el.querySelector("[role='status']")
          const say = (text, ok) => {
            status.textContent = text
            status.classList.toggle("text-success", ok)
            status.classList.toggle("text-error", !ok)
          }
          const secret = () =>
            Array.from(this.el.querySelectorAll("[data-secret]"))
              .map(el => el.textContent.trim())
              .join("\n")

          // Where the clipboard API is missing (a page not served over HTTPS),
          // copy through a selection.
          const copyBySelection = text => {
            const area = document.createElement("textarea")
            area.value = text
            area.setAttribute("readonly", "")
            area.style.position = "fixed"
            area.style.opacity = "0"
            document.body.appendChild(area)
            area.select()
            let ok = false
            try { ok = document.execCommand("copy") } catch (_e) { ok = false }
            area.remove()
            return ok
          }

          this.onCopy = async event => {
            if (!event.target.closest("[data-copy]")) return
            const text = secret()
            let ok = false
            try {
              if (navigator.clipboard && window.isSecureContext) {
                await navigator.clipboard.writeText(text)
                ok = true
              } else {
                ok = copyBySelection(text)
              }
            } catch (_e) {
              ok = copyBySelection(text)
            }
            say(ok ? "Copied to the clipboard." : "Copying failed. Select the text and copy it.", ok)
          }
          this.el.addEventListener("click", this.onCopy)

          // Reload, close, address bar: the browser shows its own prompt.
          this.beforeUnload = event => {
            event.preventDefault()
            event.returnValue = ""
          }
          window.addEventListener("beforeunload", this.beforeUnload)

          // A click on a link elsewhere on the page.
          this.onLink = event => {
            const link = event.target.closest("a[href]")
            if (!link || this.el.contains(link)) return
            if (!window.confirm(this.el.dataset.leaveMessage)) {
              event.preventDefault()
              event.stopImmediatePropagation()
            }
          }
          document.addEventListener("click", this.onLink, true)
        },
        destroyed() {
          this.el.removeEventListener("click", this.onCopy)
          window.removeEventListener("beforeunload", this.beforeUnload)
          document.removeEventListener("click", this.onLink, true)
        }
      }
    </script>
    """
  end
end
