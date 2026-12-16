# frozen_string_literal: true

require "csv"
require "digest"
require "json"

class LibraryRosterController < ApplicationController
  skip_before_action :check_xhr, raise: false
  requires_plugin "discourse-library-roster"
  requires_login
  prepend_view_path File.expand_path("../views", __dir__)
  before_action :authorize_roster

  def index
    if request.format.html? && params[:fragment] != "1"
      return render "default/empty"
    end

    render_roster
  end

  def export
    raise Discourse::InvalidAccess unless @can_manage
    _, roster = LibraryRosterStore.read(@members)
    ids = roster.sessions.values.flat_map { |s| s["seats"].filter_map { |seat| seat["user"] } }.uniq
    names = User.where(id: ids - roster.members.keys).pluck(:id, :username).to_h.transform_keys(&:to_s).merge(roster.members)
    csv = CSV.generate do |rows|
      rows << %w[date shift username]
      roster.sessions.keys.select { |key| key.include?("/") }.sort_by { |key| [key.split("/").first, key.end_with?("/Afternoon") ? 1 : 0] }.each do |key|
        shift = roster.sessions[key]
        next if shift["closed"]
        day, period = key.split("/")
        shift["seats"].each do |seat|
          next unless seat["user"]
          rows << [day, period, names[seat["user"]] || seat["user"]]
        end
      end
    end
    send_data csv, filename: "library-roster.csv", type: "text/csv; charset=utf-8"
  end

  def history
    raise Discourse::InvalidAccess unless @can_manage
    upload = params[:file]
    @csv = upload.respond_to?(:read) ? upload.read(1_000_001).to_s.force_encoding("UTF-8") : params[:csv].to_s
    raw_map = params[:name_map]
    @name_map =
      if raw_map.respond_to?(:to_unsafe_h)
        raw_map.to_unsafe_h
      elsif raw_map.is_a?(Hash)
        raw_map
      else
        {}
      end.each_with_object({}) do |(k, v), h|
        key = k.to_s.strip
        val = v.to_s.strip
        h[key] = val if key.present? && val.present?
      end
    today = Time.find_zone!(SiteSetting.library_roster_timezone).today.iso8601
    roster = LibraryRosterStore.read(@members).last
    @preview = LibraryRosterImport.new(@csv, roster, roster.members, today, name_map: @name_map)
    if params[:commit_import] == "yes" && @preview.errors.empty?
      LibraryRosterStore.update do |current, members|
        raise Discourse::InvalidAccess unless roster_manager?(members)
        commit_map = @name_map.each_with_object({}) do |(raw_name, val), resolved|
          if val == "__create_guest__"
            existing_id = current.members.find { |_, existing| existing.casecmp?(raw_name) }&.first
            unless existing_id
              current.change("add_guest", @actor, true, { name: raw_name })
              existing_id = current.members.find { |_, existing| existing.casecmp?(raw_name) }&.first
            end
            resolved[raw_name] = existing_id if existing_id
          else
            resolved[raw_name] = val
          end
        end
        @preview = LibraryRosterImport.new(@csv, current, current.members, today, name_map: commit_map)
        @preview.apply! if @preview.errors.empty?
      end
      return roster_redirect("#{Discourse.base_path}/library-roster?view=manage&tool=workload#workload") if @preview.errors.empty? && (flash[:roster_status] = "#{@preview.added} new assignments · #{@preview.skipped} unchanged rows")
    end
    if @preview.unknown_names.any? || @preview.matched_names.any?
      account_ids = roster.members.keys.reject { |id| roster.guests.key?(id) }
      users = User.where(id: account_ids).pluck(:id, :username, :name)
      emails = UserEmail.where(user_id: account_ids, primary: true).pluck(:user_id, :email).to_h
      @import_account_options = users.map do |id, username, name|
        email = emails[id]
        hint = [("@#{username}" if username.present?), email].compact.join(" · ")
        label = name.present? ? "#{name} (#{hint})" : hint
        [label, id.to_s]
      end
      roster.guests.each { |id, guest_name| @import_account_options << ["#{guest_name} (guest)", id] }
      @import_account_options.sort_by! { |label, _| label.downcase }
      @import_account_labels = @import_account_options.to_h { |label, id| [id, label] }

      @import_guesses = {}
      used_guess_ids = (@name_map.values + @preview.matched_names.values).to_set
      @preview.unknown_names.each do |raw_name|
        next if @name_map.key?(raw_name)
        needle = raw_name.downcase
        candidates = users.select do |id, username, name|
          next false if used_guess_ids.include?(id.to_s)
          first_name = name.to_s.strip.split(/\s+/).first&.downcase
          email_local = emails[id].to_s.split("@").first&.downcase
          first_name == needle || username.to_s.downcase == needle || email_local == needle
        end
        if candidates.empty?
          candidates = users.select do |id, username, name|
            next false if used_guess_ids.include?(id.to_s)
            email_local = emails[id].to_s.split("@").first.to_s.downcase
            name.to_s.downcase.include?(needle) || username.to_s.downcase.include?(needle) || email_local.include?(needle)
          end
        end
        if candidates.one?
          guessed_id = candidates.first.first.to_s
          @import_guesses[raw_name] = guessed_id
          used_guess_ids << guessed_id
        end
      end
    end
    render_roster(view: "manage", tool: "import")
  end

  def update
    return schedule if params[:operation] == "schedule"

    status_operation = params[:operation]
    LibraryRosterStore.update do |roster, members|
      can_manage = roster_manager?(members)
      raise Discourse::InvalidAccess unless can_manage || members.key?(@actor)
      if %w[accept_swap decline_swap cancel_swap].include?(status_operation) && roster.swaps.dig(params[:id], "volunteer")
        status_operation = status_operation.sub("_swap", "_volunteer")
      elsif status_operation == "volunteer_offer" && roster.offers.dig(params[:id], "auto_accept") == false
        status_operation = "propose_volunteer"
      end
      if params[:operation] == "roster_days"
        roster.change_days(params[:days], admin: current_user.admin?)
      else
        roster.change(params[:operation], @actor, can_manage, params)
      end
    end
    panel = {
      "weekday_availability" => "weekdays", "preference" => "preferences", "partner_preference" => "preferences",
      "notification_preferences" => "notifications", "review_dates" => "review", "pause" => "pause", "remove_pause" => "pause",
    }[params[:operation]]
    tool = case params[:operation]
           when "add_guest", "link_guest", "guest_block", "guest_unblock", "guest_preferences" then "guests"
           when "close_day", "reopen_day" then "closures"
           when "assign_seat", "manual_schedule" then "assignments"
           when "member_preferences" then "preferences"
           when "roster_days" then "days"
    end
    view = tool ? "manage" : params[:view].presence_in(%w[calendar availability shifts swaps manage])
    query = { view: view, tool: tool || params[:tool].presence_in(%w[assignments]), panel: panel, month: valid_month(params[:month])&.strftime("%Y-%m") }.compact
    path = "#{Discourse.base_path}/library-roster"
    path += "?#{query.to_query}" if query.any?
    flash[:roster_status] = status_message_for(status_operation)
    roster_redirect(path)
  rescue LibraryRoster::GuestLinkConflict => error
    flash[:guest_link_error] = error.message
    roster_redirect("#{Discourse.base_path}/library-roster?panel=guests#guest-volunteers")
  end

  private

  def valid_month(value)
    Date.iso8601("#{value}-01") if value.to_s.match?(/\A[0-9]{4}-(?:0[1-9]|1[0-2])\z/)
  end

  def render_roster(view: nil, tool: nil)
    _, @roster = LibraryRosterStore.read(@members)
    @members = @roster.members
    @today = Time.find_zone!(SiteSetting.library_roster_timezone).today.iso8601
    ids = @roster.sessions.values.flat_map { |s| s["seats"].filter_map { |seat| seat["user"] } }
    ids += @roster.swap_history.flat_map { |e| e.values_at("actor", "from", "to").compact }
    ids += Array(@roster.swap_notices[@actor]).filter_map { |n| n["with"] }
    ids.uniq!
    @names = User.where(id: ids - @members.keys).pluck(:id, :username).to_h.transform_keys(&:to_s).merge(@members)
    @my_shifts = @roster.sessions.select do |key, shift|
      key.split("/").first >= @today && shift["seats"].any? { |seat| seat["user"] == @actor }
    end.sort_by { |key, _| [key.split("/").first, key.end_with?("/Afternoon") ? 1 : 0] }
    @views = { "calendar" => "Calendar" }
    if @members.key?(@actor)
      @views.merge!("availability" => "Availability", "shifts" => "My shifts", "swaps" => "Swaps")
    end
    @views["manage"] = "Manage roster" if @can_manage
    @tools = {
      "generate" => "Generate shifts",
      "assignments" => "Edit assignments",
      "preferences" => "Librarian preferences",
      "reviews" => "Availability reviews",
      "unavailable" => "Who’s unavailable",
      "workload" => "Workload",
      "swap_history" => "Swap history",
      "closures" => "Library closures",
      "guests" => "Guest volunteers",
      "import" => "Import & export",
    }
    @tools["days"] = "Library open days" if current_user.admin?
    @tool = (tool || params[:tool]).presence_in(@tools.keys) || "generate"
    legacy_tool = { "guests" => "guests", "closures" => "closures", "scheduled" => "assignments" }[params[:panel]]
    @tool = legacy_tool if legacy_tool && @can_manage
    @tool = "workload" if params[:sort] && !params[:tool] && @can_manage
    @view = (view || params[:view] || ("manage" if legacy_tool || params[:sort])).presence_in(@views.keys) || "calendar"
    @current_month = Date.iso8601(@today).beginning_of_month
    @month = valid_month(params[:month]) || @current_month
    @swap_count = @roster.swaps.values.count { |swap| swap["to"] == @actor }
    @swap_count += Array(@roster.swap_notices[@actor]).size
    @swap_count += @roster.offers.count do |id, offer|
      offer["from"] != @actor &&
        !@roster.rejected_offer?(id, @actor) &&
        !@roster.pending_offer_proposal?(id, @actor) &&
        @roster.offer_actionable_for?(offer, @actor)
    end
    if @can_manage && @view == "manage" && @tool == "generate"
      published = @roster.published_through
      @next_start = published ? Date.iso8601(published) + 1 : Date.iso8601(@today)
      @next_start += 1 until @roster.days.empty? || @roster.days.include?(@next_start.strftime("%A"))
    end
    if @can_manage && @view == "manage" && @tool == "workload"
      @workload_columns = { "name" => "Librarian", "rostered" => "Total rostered", "upcoming" => "Upcoming", "rate" => "% since first shift" }
      @sort = @workload_columns.key?(params[:sort]) ? params[:sort] : "rostered"
      @ascending = params[:direction] == "asc" || (params[:direction].nil? && @sort == "name")
      @workload_rows = @roster.workload.sort_by { |id, _| [@members.fetch(id).downcase, id.to_i] }
      if @sort == "name"
        @workload_rows.reverse! unless @ascending
      else
        @workload_rows.sort_by! { |id, row| [row.fetch(@sort.to_sym) * (@ascending ? 1 : -1), @members.fetch(id).downcase, id.to_i] }
      end
    end
    if request.format.json?
      @ember_fragment = true
      html = render_to_string(template: "library_roster/index", layout: false, formats: [:html])
      url =
        if request.get?
          request.fullpath.sub(/\.json(?=\?|\z)/, "")
        else
          query = {
            view: @view,
            tool: (@tool if @view == "manage"),
            month: (@month.strftime("%Y-%m") if params[:month].present?),
          }.compact
          base = "#{Discourse.base_path}/library-roster"
          query.any? ? "#{base}?#{query.to_query}" : base
        end
      fragment = flash[:roster_fragment].presence
      url = "#{url}##{fragment}" if fragment
      render json: { html: html, url: url }
    else
      render template: "library_roster/index", layout: "no_ember"
    end
  end

  def roster_redirect(path)
    if request.format.json?
      uri = URI.parse(path)
      flash[:roster_fragment] = uri.fragment if uri.fragment.present?
      json_path = "#{uri.path}.json"
      json_path += "?#{uri.query}" if uri.query.present?
      redirect_to json_path, status: :see_other
    else
      redirect_to path, status: :see_other
    end
  end

  def schedule
    raise Discourse::InvalidAccess unless @can_manage

    if params[:preview_token].blank?
      prepare_schedule(LibraryRosterStore.read(@members).last)
    else
      published = false
      LibraryRosterStore.update(reconcile_calendar: true) do |roster, members|
        raise Discourse::InvalidAccess unless roster_manager?(members)
        prepare_schedule(roster)
        published = @proposed.any? && params[:preview_token] == @preview_token
        raise ActiveRecord::Rollback unless published
      end
      if published
        flash[:roster_status] = "Shifts added to the roster."
        return roster_redirect("#{Discourse.base_path}/library-roster?panel=scheduled#roster-table")
      end
      @preview_changed = true
    end

    render_roster(view: "manage", tool: "generate")
  end

  def prepare_schedule(roster)
    @regenerate = params[:regenerate] == "1"
    previous = roster.sessions.transform_values { |shift| shift["seats"].map { |seat| seat["user"] } } if @regenerate
    scheduled = roster.change("schedule", @actor, true, params)
    assignments = scheduled.to_h do |key|
      [key, roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }]
    end
    @proposed = assignments.transform_values { |ids| ids.map { |id| roster.members[id] } }
    dates = @proposed.keys.map { |key| key.split("/").first }.uniq
    @generated_from, @generated_through = dates.minmax
    @unchecked_librarians = roster.members.except(*roster.guests.keys).filter_map do |id, name|
      through = roster.preference(id)["through"].to_s
      [name, through] if dates.any? { |day| day > through && roster.available_on_date?(id, day) }
    end.sort_by { |name, _| name.downcase }
    payload = [params[:day], params[:weeks], @regenerate, previous&.slice(*scheduled), assignments, @proposed]
    @preview_token = Digest::SHA256.hexdigest(JSON.generate(payload))
  end

  def status_message_for(operation)
    {
      "add_guest" => "Guest added.",
      "guest_block" => "Guest availability saved.",
      "guest_unblock" => "Guest availability saved.",
      "guest_preferences" => "Guest preferences saved.",
      "link_guest" => "Shifts and history linked.",
      "offer_swap" => "Open offer posted.",
      "propose_swap" => "Swap proposal sent.",
      "withdraw_offer" => "Offer withdrawn.",
      "reject_offer" => "Offer rejected.",
      "claim_offer" => "Swap updated.",
      "volunteer_offer" => "You volunteered for the shift.",
      "propose_volunteer" => "Volunteer request sent.",
      "accept_swap" => "Swap accepted. Both shifts updated.",
      "accept_volunteer" => "Volunteer accepted. Shift updated.",
      "decline_swap" => "Swap declined.",
      "decline_volunteer" => "Volunteer request declined.",
      "cancel_swap" => "Proposal withdrawn.",
      "cancel_volunteer" => "Volunteer request withdrawn.",
      "dismiss_swap_notice" => "Notice dismissed.",
      "pause" => "Time away saved.",
      "remove_pause" => "Time away removed.",
      "block" => "Marked unavailable.",
      "unblock" => "Marked available.",
      "cover" => "You volunteered for this shift.",
      "volunteer" => "You volunteered for this shift.",
      "withdraw_signup" => "Sign-up withdrawn.",
      "notification_preferences" => "Notification preferences saved.",
      "partner_preference" => "Shift partner saved.",
      "weekday_availability" => "Usual availability saved.",
      "preference" => "Shift preferences saved.",
      "member_preferences" => "Librarian preferences saved.",
      "review_dates" => "Availability review saved.",
      "assign_seat" => "Assignment saved.",
      "manual_schedule" => "Shift scheduled.",
      "close_day" => "Library closed.",
      "reopen_day" => "Library reopened. Shifts are open for cover.",
      "roster_days" => "Library open days saved.",
    }[operation]
  end

  def roster_manager?(members)
    return true if current_user.admin?
    return false unless members.key?(@actor)
    manager_group_ids = SiteSetting.library_roster_manager_groups_map
    manager_group_ids.any? && current_user.in_any_groups?(manager_group_ids)
  end

  def authorize_roster
    @actor = current_user.id.to_s
    @members = LibraryRosterStore.members
    @can_manage = roster_manager?(@members)
    raise Discourse::InvalidAccess unless @can_manage || @members.key?(@actor)
    @calendar = Topic.find_by(id: SiteSetting.library_roster_calendar_topic_id)
    raise Discourse::NotFound unless @calendar
    guardian.ensure_can_see!(@calendar)
  end
end
