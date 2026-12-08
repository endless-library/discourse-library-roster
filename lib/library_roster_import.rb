# frozen_string_literal: true

require "csv"
require "date"

class LibraryRosterImport
  class Invalid < StandardError; end

  attr_reader :added, :skipped, :errors, :unknown_names, :matched_names, :changes

  def initialize(text, roster, members, today, name_map: {})
    @roster = roster
    @members = members
    @names = members.keys.group_by { |id| members.fetch(id).downcase }
    @name_map = name_map.to_h.each_with_object({}) do |(raw, id), mapped|
      key = raw.to_s.strip.downcase
      val = id.to_s
      if !key.empty? && (members.key?(val) || val == "__create_guest__")
        mapped[key] = val == "__create_guest__" ? "guest-preview:#{key}" : val
      end
    end
    @today = today
    @changes = {}
    @errors = []
    @unknown_names = []
    @matched_names = {}
    @added = @skipped = 0
    raise Invalid, "Choose a UTF-8 CSV under 1 MB." unless text.valid_encoding? && text.bytesize <= 1_000_000
    rows = CSV.parse(text.delete_prefix("\uFEFF"), skip_blanks: true)
    sheet_header = rows.index { |r| %w[saturday sunday].all? { |d| r.any? { |v| v.to_s.strip.downcase == d } } }
    if sheet_header
      read_weekend_sheet(rows.drop(sheet_header))
      return
    end
    header = rows.shift.to_a.map { |v| v.to_s.strip.downcase }
    if ![%w[date shift username], %w[date shift username status]].include?(header)
      raise Invalid, "Use the columns date,shift,username and optionally status."
    end
    raise Invalid, "The CSV contains no assignments." if rows.empty?
    rows.each_with_index do |row, index|
      begin
        raise Invalid, "Unexpected number of columns." unless row.size == header.size
        add_row(*row.first(3).map { |v| v.to_s.strip })
      rescue Invalid => e
        @errors << "Row #{index + 2}: #{e.message}"
      end
    end
  rescue CSV::MalformedCSVError, Invalid => e
    @errors << e.message
  end

  def apply!
    raise Invalid, errors.first unless errors.empty?
    @roster.sessions.merge!(@changes)
  end

  private

  def read_weekend_sheet(rows)
    header = rows.shift.map { |v| v.to_s.strip.downcase }
    groups = ["sat morning", "sat afternoon", "sun morning", "sun afternoon"]
    columns = groups.map { |group| header.index(group) }
    raise Invalid, "Missing morning or afternoon column headers." if columns.any?(&:nil?)
    rows.each_with_index do |row, index|
      ["saturday", "sunday"].each_with_index do |weekday, d|
        raw = row[header.index(weekday)].to_s.strip
        next if raw.empty?
        begin
          date = if raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)
            Date.iso8601(raw)
          else
            cleaned = raw.sub(/\A(?:Sat|Sun)\s+/i, "")
            raise Date::Error unless cleaned.match?(/\A\d{1,2} [A-Za-z]{3} (?:\d{2}|\d{4})\z/)
            Date.strptime(cleaned, cleaned.split.last.size == 2 ? "%d %b %y" : "%d %b %Y")
          end
          raise Invalid, "Date does not match #{weekday} column." unless date.strftime("%A").downcase == weekday
          LibraryRoster::PERIODS.each_with_index do |period, p|
            start = columns[d * 2 + p]
            row.slice(start, 2).to_a.each do |name|
              name = name.to_s.strip
              next if name.empty? || name.casecmp?("library closed")
              add_row(date.iso8601, period, name)
            end
          end
        rescue Date::Error, Invalid => e
          @errors << "Sheet row #{index + 2}, #{weekday}: #{e.message}"
        end
      end
    end
    raise Invalid, "No assignments found." if @errors.empty? && @added + @skipped == 0
  end

  def add_row(day, period, username)
    date = Date.iso8601(day)
    raise Invalid, "Use a valid date in YYYY-MM-DD format." unless date.iso8601 == day
    period = period.capitalize
    raise Invalid, "Shift must be Morning or Afternoon." if !LibraryRoster::PERIODS.include?(period)
    mapped_id = @name_map[username.downcase]
    if mapped_id
      id = mapped_id
    else
      matches = @names[username.downcase]
      unless matches
        @unknown_names << username unless @unknown_names.any? { |n| n.casecmp?(username) }
        raise Invalid, "Unknown librarian username #{username.inspect}."
      end
      raise Invalid, "More than one volunteer uses #{username.inspect}. Link the guest to their account or use a distinct roster name." unless matches.one?
      id = matches.first
    end
    @matched_names[username] = id unless @matched_names.keys.any? { |k| k.casecmp?(username) }
    key = "#{day}/#{period}"
    raise Invalid, "An all-day record already exists for #{day}." if @roster.sessions.key?(day)
    shift = @changes[key] ||= begin
      existing = @roster.sessions[key] || { "seats" => [{}, {}] }
      existing.merge("seats" => existing.fetch("seats").map(&:dup))
    end
    raise Invalid, "#{key} is closed." if shift["closed"]
    seat = shift["seats"].find { |entry| entry["user"] == id }
    if seat
      @skipped += 1
    else
      seat = shift["seats"].find { |entry| entry["user"].nil? }
      raise Invalid, "#{key} already has two librarians." unless seat
      seat.delete("automatic")
      seat["user"] = id
      @added += 1
    end
  rescue Date::Error
    raise Invalid, "Use a valid date in YYYY-MM-DD format."
  end
end
