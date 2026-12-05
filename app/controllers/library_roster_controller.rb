# frozen_string_literal: true

require "digest"
require "json"

class LibraryRosterController < ApplicationController
  skip_before_action :check_xhr, raise: false
  requires_plugin "discourse-library-roster"
  requires_login
  prepend_view_path File.expand_path("../views", __dir__)
  before_action :authorize_roster

  def index
    _, @roster = LibraryRosterStore.read(@members)
    @members = @roster.members
    @today = Time.find_zone!(SiteSetting.library_roster_timezone).today.iso8601
    ids = @roster.sessions.values.flat_map { |s| s["seats"].filter_map { |seat| seat["user"] } }.uniq
    @names = User.where(id: ids - @members.keys).pluck(:id, :username).to_h.transform_keys(&:to_s).merge(@members)
    @my_shifts = @roster.sessions.select do |key, shift|
      key.split("/").first >= @today && shift["seats"].any? { |seat| seat["user"] == @actor }
    end.sort_by { |key, _| [key.split("/").first, key.end_with?("/Afternoon") ? 1 : 0] }
    if @can_manage
      @workload_columns = { "name" => "Librarian", "rostered" => "Total rostered", "upcoming" => "Upcoming" }
      @sort = @workload_columns.key?(params[:sort]) ? params[:sort] : "rostered"
      @ascending = params[:direction] == "asc" || (params[:direction].nil? && @sort == "name")
      @workload_rows = @roster.workload.sort_by { |id, _| [@members.fetch(id).downcase, id.to_i] }
      if @sort == "name"
        @workload_rows.reverse! unless @ascending
      else
        @workload_rows.sort_by! { |id, row| [row.fetch(@sort.to_sym) * (@ascending ? 1 : -1), @members.fetch(id).downcase, id.to_i] }
      end
    end
    render template: "library_roster/index", layout: "no_ember"
  end

  def history
    raise Discourse::InvalidAccess unless @can_manage
    upload = params[:file]
    @csv = upload.respond_to?(:read) ? upload.read(1_000_001).to_s.force_encoding("UTF-8") : params[:csv].to_s
    today = Time.find_zone!(SiteSetting.library_roster_timezone).today.iso8601
    roster = LibraryRosterStore.read(@members).last
    @preview = LibraryRosterImport.new(@csv, roster, roster.members, today)
    if params[:commit_import] == "yes" && @preview.errors.empty?
      LibraryRosterStore.update do |current, members|
        raise Discourse::InvalidAccess unless roster_manager?(members)
        @preview = LibraryRosterImport.new(@csv, current, current.members, today)
        @preview.apply! if @preview.errors.empty?
      end
      return redirect_to("#{Discourse.base_path}/library-roster#workload", status: :see_other) if @preview.errors.empty?
    end
    render template: "library_roster/history", layout: "no_ember"
  end

  def update
    return schedule if params[:operation] == "schedule"

    LibraryRosterStore.update do |roster, members|
      can_manage = roster_manager?(members)
      raise Discourse::InvalidAccess unless can_manage || members.key?(@actor)
      if params[:operation] == "roster_days"
        roster.change_days(params[:days], admin: current_user.admin?)
      else
        roster.change(params[:operation], @actor, can_manage, params)
      end
    end
    path = "#{Discourse.base_path}/library-roster"
    path += "?panel=guests#guest-volunteers" if %w[add_guest link_guest guest_block guest_unblock].include?(params[:operation])
    path += "?panel=preferences#shift-preferences" if %w[preference partner_preference].include?(params[:operation])
    path += "?panel=notifications#roster-notifications" if params[:operation] == "notification_preferences"
    path += "?panel=review#review-dates" if params[:operation] == "review_dates"
    path += "?panel=closures#library-closures" if %w[close_day reopen_day].include?(params[:operation])
    path += "?panel=scheduled#roster-table" if params[:operation] == "assign_seat"
    redirect_to path, status: :see_other
  rescue LibraryRoster::GuestLinkConflict => error
    flash[:guest_link_error] = error.message
    redirect_to "#{Discourse.base_path}/library-roster?panel=guests#guest-volunteers", status: :see_other
  end

  private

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
        return redirect_to("#{Discourse.base_path}/library-roster?panel=scheduled#roster-table", status: :see_other)
      end
      @preview_changed = true
    end

    render template: "library_roster/schedule", layout: "no_ember"
  end

  def prepare_schedule(roster)
    existing = roster.sessions.keys
    roster.change("schedule", @actor, true, params)
    assignments = (roster.sessions.keys - existing).to_h do |key|
      [key, roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }]
    end
    @proposed = assignments.transform_values { |ids| ids.map { |id| roster.members[id] } }
    dates = @proposed.keys.map { |key| key.split("/").first }.uniq
    @generated_through = dates.max
    @unchecked_librarians = roster.members.except(*roster.guests.keys).filter_map do |id, name|
      through = roster.preference(id)["through"].to_s
      name if dates.any? { |day| day > through && !roster.paused?(id, day) }
    end.sort_by(&:downcase)
    payload = [params[:day], params[:weeks], assignments, @proposed, @unchecked_librarians]
    @preview_token = Digest::SHA256.hexdigest(JSON.generate(payload))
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
