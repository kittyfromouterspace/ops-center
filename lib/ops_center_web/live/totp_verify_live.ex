defmodule OpsCenterWeb.TotpVerifyLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenter.Accounts.BackupCode
  alias OpsCenter.Accounts.TOTP

  @max_totp_attempts 5
  @lockout_ms 300_000

  @impl true
  def mount(params, session, socket) do
    user = socket.assigns.current_user
    # B-5106: a sensitive action asks for a fresh code even in a verified
    # session, then goes back to the page it came from.
    step_up? = params["step_up"] == "1"

    if !user || !user.totp_enabled do
      {:ok, push_navigate(socket, to: ~p"/")}
    else
      totp_verified = Map.get(session, "totp_verified", false)

      if totp_verified and not step_up? do
        {:ok, push_navigate(socket, to: ~p"/")}
      else
        {:ok,
         socket
         |> assign(page_title: "Verify Identity", error: nil, mode: :totp)
         |> assign(:step_up, if(step_up?, do: params["return_to"] || "/"))
         # Where AuthController parked the user before demanding the second
         # factor. Success sends them back there directly.
         |> assign(:return_to, Map.get(session, "return_to", "/"))}
      end
    end
  end

  @impl true
  def handle_event("verify_totp", %{"code" => code}, socket) do
    user = socket.assigns.current_user
    bucket = "totp_verify:#{user.id}"

    case OpsCenter.RateLimiter.hit(bucket, @lockout_ms, @max_totp_attempts) do
      {:deny, _limit} ->
        AuthEvent.log_event(%{
          user_id: user.id,
          event_type: "totp_locked",
          metadata: %{}
        })

        {:noreply, assign(socket, error: "Too many failed attempts. Try again in 5 minutes.")}

      {:allow, count} ->
        code = String.trim(code)

        if TOTP.valid_code?(user.totp_secret, code) do
          AuthEvent.log_event(%{
            user_id: user.id,
            event_type: "totp_verified",
            metadata: %{}
          })

          # LiveViews cannot write the session cookie, so completion rides a
          # controller round-trip. The proof is a server-signed, 60s token bound
          # to this user — an endpoint that flipped `totp_verified` from a bare
          # query param was a 2FA bypass; this one is unforgeable without the
          # signing secret and useless without this session's user.
          {:noreply,
           socket
           |> put_flash(:info, "Identity verified")
           |> redirect(to: ~p"/totp-callback?proof=#{verify_proof(user, socket.assigns.step_up)}")}
        else
          AuthEvent.log_event(%{
            user_id: user.id,
            event_type: "totp_failed",
            metadata: %{attempt: count}
          })

          remaining = @max_totp_attempts - count

          error =
            if remaining > 0,
              do: "Invalid code. #{remaining} attempt(s) remaining.",
              else: "Invalid code."

          {:noreply, assign(socket, error: error)}
        end
    end
  end

  def handle_event("use_backup_code", _params, socket) do
    {:noreply, assign(socket, mode: :backup)}
  end

  def handle_event("use_totp", _params, socket) do
    {:noreply, assign(socket, mode: :totp, error: nil)}
  end

  def handle_event("verify_backup", %{"code" => code}, socket) do
    user = socket.assigns.current_user
    bucket = "totp_verify:#{user.id}"

    case OpsCenter.RateLimiter.hit(bucket, @lockout_ms, @max_totp_attempts) do
      {:deny, _limit} ->
        {:noreply, assign(socket, error: "Too many failed attempts. Try again in 5 minutes.")}

      {:allow, _count} ->
        code = code |> String.trim() |> String.downcase()

        case BackupCode.list_for_user(user.id) do
          {:ok, backup_codes} ->
            matching =
              Enum.find(backup_codes, fn bc ->
                TOTP.verify_backup_code(code, bc.code_hash)
              end)

            if matching do
              # authz: the signed-in user's own backup code, after a code match
              BackupCode.use_code(matching, authorize?: false)

              AuthEvent.log_event(%{
                user_id: user.id,
                event_type: "backup_code_used",
                metadata: %{}
              })

              {:noreply,
               socket
               |> put_flash(:info, "Identity verified via backup code")
               |> redirect(to: ~p"/totp-callback?proof=#{verify_proof(user, socket.assigns.step_up)}")}
            else
              {:noreply, assign(socket, error: "Invalid backup code.")}
            end

          _ ->
            {:noreply, assign(socket, error: "Could not verify backup code.")}
        end
    end
  end

  # Server-signed proof that THIS user just passed the second factor. The
  # callback verifies signature, freshness and user binding before flipping the
  # session flag.
  defp verify_proof(user, nil) do
    Phoenix.Token.sign(OpsCenterWeb.Endpoint, "totp_verify", %{user_id: user.id})
  end

  # B-5106: signed, so the callback can trust where to return (it still
  # accepts only a local path).
  defp verify_proof(user, return_to) do
    Phoenix.Token.sign(OpsCenterWeb.Endpoint, "totp_verify", %{
      user_id: user.id,
      return_to: return_to
    })
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-h-screen flex items-center justify-center p-4">
      <div class="cyber-card p-8 w-full max-w-md">
        <div class="text-center mb-6">
          <div class="flex justify-center mb-4">
            <span class="hero-shield-check-solid size-12 text-primary" />
          </div>
          <h1 class="text-lg font-bold tracking-wider text-primary glow-cyan">
            IDENTITY VERIFICATION
          </h1>
          <p class="text-xs tracking-wider text-base-content/40 uppercase mt-1">
            Two-factor authentication required
          </p>
        </div>

        <div class="hud-divider mb-6"></div>

        <%!-- TOTP Mode --%>
        <div :if={@mode == :totp}>
          <form phx-submit="verify_totp" class="space-y-4">
            <div>
              <label class="label text-xs tracking-wider uppercase text-base-content/60">
                Enter your 6-digit authenticator code
              </label>
              <input
                type="text"
                name="code"
                placeholder="000000"
                maxlength="6"
                pattern="[0-9]{6}"
                inputmode="numeric"
                autocomplete="one-time-code"
                autofocus
                class="input input-bordered w-full font-mono text-xl tracking-[0.5em] text-center"
                required
              />
            </div>

            <p :if={@error} class="text-error text-xs text-center">{@error}</p>

            <button type="submit" class="btn btn-primary w-full">
              VERIFY
            </button>
          </form>

          <div class="mt-4 text-center">
            <button phx-click="use_backup_code" class="btn btn-ghost btn-sm text-xs">
              Use a backup code instead
            </button>
          </div>
        </div>

        <%!-- Backup Code Mode --%>
        <div :if={@mode == :backup}>
          <form phx-submit="verify_backup" class="space-y-4">
            <div>
              <label class="label text-xs tracking-wider uppercase text-base-content/60">
                Enter one of your backup recovery codes
              </label>
              <input
                type="text"
                name="code"
                placeholder="xxxxxxxx"
                autofocus
                class="input input-bordered w-full font-mono text-lg tracking-widest text-center"
                required
              />
            </div>

            <p :if={@error} class="text-error text-xs text-center">{@error}</p>

            <button type="submit" class="btn btn-primary w-full">
              VERIFY BACKUP CODE
            </button>
          </form>

          <div class="mt-4 text-center">
            <button phx-click="use_totp" class="btn btn-ghost btn-sm text-xs">
              Use authenticator app instead
            </button>
          </div>
        </div>

        <div class="hud-divider mt-6 mb-4"></div>

        <div class="text-center">
          <.link href="/sign-out" class="text-xs text-error/60 hover:text-error tracking-wider">
            Sign out
          </.link>
        </div>
      </div>
    </div>
    """
  end
end
