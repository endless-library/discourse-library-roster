# frozen_string_literal: true

require "minitest/autorun"
require "date"
require_relative "../lib/library_roster"

module Discourse
  class InvalidAccess < StandardError; end unless defined?(InvalidAccess)
  class InvalidParameters < StandardError; end unless defined?(InvalidParameters)
end

class SwapTest < Minitest::Test
  def setup
    @sat = "2026-12-05"
    @sun = "2026-12-06"
    @users = (1..6).to_h { |i| [i.to_s, "user#{i}"] }
    @state = {
      "sessions" => {
        "#{@sat}/Morning" => { "seats" => [{ "user" => "1" }, { "user" => "2" }] },
        "#{@sat}/Afternoon" => { "seats" => [{ "user" => "3" }, { "user" => "4" }] },
        "#{@sun}/Morning" => { "seats" => [{ "user" => "5" }, { "user" => "6" }] },
        "#{@sun}/Afternoon" => { "seats" => [{ "user" => "2" }, { "user" => "3" }] },
      },
    }
    @roster = LibraryRoster.new(@state, @users, @sat)
  end

  def seats(key)
    @roster.sessions.fetch(key)["seats"].map { |seat| seat["user"] }
  end

  def open_offer(auto_accept: nil, owner: "1", key: "#{@sat}/Morning")
    params = { offered: key }
    params[:auto_accept] = auto_accept if auto_accept
    @roster.change("offer_swap", owner, false, params)
    @roster.offers.keys.last
  end

  def request_swap(offer_id, claimant: "5", wanted: "#{@sun}/Morning")
    @roster.change("claim_offer", claimant, false, id: offer_id, wanted: wanted)
    @roster.swaps.keys.last
  end

  def request_volunteer(offer_id, volunteer: "5")
    @roster.change("volunteer_offer", volunteer, false, id: offer_id)
    @roster.swaps.keys.last
  end

  def notice_for(user_id)
    @roster.swap_notices.fetch(user_id).first
  end

  def history_actions
    @roster.swap_history.map { |entry| entry["action"] }
  end

  def test_requesting_an_open_swap_records_one_pending_proposal_without_moving_shifts
    before = Marshal.load(Marshal.dump(@roster.sessions))
    offer_id = open_offer(auto_accept: "0")

    2.times { request_swap(offer_id) }

    assert_equal before, @roster.sessions
    assert_equal 1, @roster.swaps.size
    proposal = @roster.swaps.values.fetch(0)
    assert_equal "5", proposal["from"]
    assert_equal "#{@sun}/Morning", proposal["offered"]
    assert_equal "1", proposal["to"]
    assert_equal "#{@sat}/Morning", proposal["wanted"]
    assert_equal offer_id, proposal["offer_id"]
    assert_equal [offer_id], @roster.offers.keys
    assert_equal %w[offer_swap propose_swap], history_actions
  end

  def test_a_pending_swap_request_blocks_a_second_request_type_for_the_same_offer
    offer_id = open_offer(auto_accept: "0")
    request_swap(offer_id)

    assert_raises(Discourse::InvalidParameters) { @roster.change("volunteer_offer", "5", false, id: offer_id) }

    assert_equal 1, @roster.swaps.size
    refute @roster.swaps.values.first["volunteer"]
  end

  def test_a_pending_volunteer_request_blocks_a_swap_request_for_the_same_offer
    offer_id = open_offer(auto_accept: "0")
    request_volunteer(offer_id)

    assert_raises(Discourse::InvalidParameters) do
      @roster.change("claim_offer", "5", false, id: offer_id, wanted: "#{@sun}/Morning")
    end

    assert_equal 1, @roster.swaps.size
    assert @roster.swaps.values.first["volunteer"]
  end

  def test_owner_acceptance_swaps_both_shifts_and_notifies_the_requester
    offer_id = open_offer(auto_accept: "0")
    swap_id = request_swap(offer_id)

    @roster.change("accept_swap", "1", false, id: swap_id)

    assert_equal %w[5 2], seats("#{@sat}/Morning")
    assert_equal %w[1 6], seats("#{@sun}/Morning")
    assert_empty @roster.offers
    assert_empty @roster.swaps
    notice = notice_for("5")
    assert_equal({ "with" => "1", "gave" => "#{@sun}/Morning", "took" => "#{@sat}/Morning" }, notice.slice("with", "gave", "took"))
    assert_nil @roster.swap_notices["1"]
    assert_equal %w[offer_swap propose_swap accept_swap], history_actions
  end

  def test_requester_can_dismiss_an_acceptance_notice
    offer_id = open_offer(auto_accept: "0")
    swap_id = request_swap(offer_id)
    @roster.change("accept_swap", "1", false, id: swap_id)
    notice = notice_for("5")

    @roster.change("dismiss_swap_notice", "5", false, id: notice["id"])

    assert_nil @roster.swap_notices["5"]
  end

  def test_owner_decline_is_silent_and_leaves_the_offer_open
    offer_id = open_offer(auto_accept: "0")
    swap_id = request_swap(offer_id)

    @roster.change("decline_swap", "1", false, id: swap_id)

    assert_empty @roster.swaps
    assert_equal [offer_id], @roster.offers.keys
    assert_equal %w[1 2], seats("#{@sat}/Morning")
    assert_equal %w[5 6], seats("#{@sun}/Morning")
    assert_empty @roster.swap_notices
  end

  def test_requester_withdrawing_a_swap_notifies_the_owner
    offer_id = open_offer(auto_accept: "0")
    swap_id = request_swap(offer_id)

    @roster.change("cancel_swap", "5", false, id: swap_id)

    assert_empty @roster.swaps
    assert_equal [offer_id], @roster.offers.keys
    notice = notice_for("1")
    assert_equal "cancelled_swap", notice["kind"]
    assert_equal "#{@sat}/Morning", notice["gave"]
    assert_equal "#{@sun}/Morning", notice["took"]
  end

  def test_only_the_recipient_can_respond_and_only_the_requester_can_withdraw
    offer_id = open_offer(auto_accept: "0")
    swap_id = request_swap(offer_id)

    assert_raises(Discourse::InvalidAccess) { @roster.change("decline_swap", "5", false, id: swap_id) }
    assert_raises(Discourse::InvalidAccess) { @roster.change("accept_swap", "5", false, id: swap_id) }
    assert_raises(Discourse::InvalidAccess) { @roster.change("cancel_swap", "1", false, id: swap_id) }

    assert_equal 1, @roster.swaps.size
  end

  def test_withdrawing_an_offer_invalidates_requests_and_notifies_requesters
    offer_id = open_offer(auto_accept: "0")
    request_swap(offer_id)

    assert_raises(Discourse::InvalidAccess) { @roster.change("withdraw_offer", "5", false, id: offer_id) }
    @roster.change("withdraw_offer", "1", false, id: offer_id)

    assert_empty @roster.offers
    assert_empty @roster.swaps
    assert_equal %w[1 2], seats("#{@sat}/Morning")
    notice = notice_for("5")
    assert_equal "withdrawn_swap", notice["kind"]
    assert_equal "#{@sat}/Morning", notice["took"]
    assert_equal "withdraw_offer", history_actions.last
  end

  def test_accepting_one_request_closes_the_offer_and_other_requests
    offer_id = open_offer(auto_accept: "0")
    accepted_id = request_swap(offer_id, claimant: "5", wanted: "#{@sun}/Morning")
    other_id = request_swap(offer_id, claimant: "3", wanted: "#{@sat}/Afternoon")

    @roster.change("accept_swap", "1", false, id: accepted_id)

    assert_equal %w[5 2], seats("#{@sat}/Morning")
    assert_equal %w[1 6], seats("#{@sun}/Morning")
    assert_equal %w[3 4], seats("#{@sat}/Afternoon")
    assert_empty @roster.offers
    assert_empty @roster.swaps
    assert_equal 1, @roster.swap_notices["5"].size
    assert_nil @roster.swap_notices["3"]
    assert_raises(Discourse::InvalidParameters) { @roster.change("accept_swap", "1", false, id: other_id) }
  end

  def test_claiming_an_auto_accept_offer_swaps_immediately_and_notifies_the_owner
    offer_id = open_offer

    @roster.change("claim_offer", "5", false, id: offer_id, wanted: "#{@sun}/Morning")

    assert_equal %w[5 2], seats("#{@sat}/Morning")
    assert_equal %w[1 6], seats("#{@sun}/Morning")
    assert_empty @roster.offers
    assert_empty @roster.swaps
    notice = notice_for("1")
    assert_equal({ "with" => "5", "gave" => "#{@sat}/Morning", "took" => "#{@sun}/Morning" }, notice.slice("with", "gave", "took"))
    assert_equal %w[offer_swap claim_offer], history_actions
  end

  def test_claiming_an_offer_requires_a_matching_shift
    offer_id = open_offer(auto_accept: "0")
    before = Marshal.load(Marshal.dump(@roster.sessions))

    [["5", nil], ["5", ""], ["5", "#{@sat}/Morning"], ["4", "#{@sun}/Afternoon"], ["1", "#{@sun}/Morning"]].each do |claimant, wanted|
      assert_raises(Discourse::InvalidParameters) do
        @roster.change("claim_offer", claimant, false, id: offer_id, wanted: wanted)
      end
    end

    assert_equal before, @roster.sessions
    assert_empty @roster.swaps
    assert_equal [offer_id], @roster.offers.keys
  end

  def test_swapless_volunteer_requires_eligibility
    key = "#{@sat}/Morning"
    assert @roster.volunteer_possible?("1", key, "5")
    refute @roster.volunteer_possible?("1", key, "1")
    refute @roster.volunteer_possible?("1", key, "2")

    @roster.change("block", "5", false, day: @sat, period: "Morning")
    refute @roster.volunteer_possible?("1", key, "5")
    @roster.change("unblock", "5", false, day: @sat, period: "Morning")
    assert @roster.volunteer_possible?("1", key, "5")
  end

  def test_swapless_volunteer_preserves_required_partners
    @roster.change("partner_preference", "2", false, partner_mode: "only", partner_id: "1")

    refute @roster.volunteer_possible?("1", "#{@sat}/Morning", "5")
  end

  def test_automatic_swapless_volunteer_moves_only_the_offered_shift_and_notifies_the_owner
    offer_id = open_offer

    @roster.change("volunteer_offer", "5", false, id: offer_id)

    assert_equal %w[5 2], seats("#{@sat}/Morning")
    assert_equal %w[5 6], seats("#{@sun}/Morning")
    assert_empty @roster.offers
    assert_empty @roster.swaps
    notice = notice_for("1")
    assert_equal "volunteer", notice["kind"]
    assert_equal "5", notice["with"]
    assert_equal "#{@sat}/Morning", notice["gave"]
    assert_nil notice["took"]
    assert_equal %w[offer_swap volunteer_offer], history_actions
  end

  def test_volunteer_request_requires_owner_confirmation_and_acceptance_updates_the_shift
    before = Marshal.load(Marshal.dump(@roster.sessions))
    offer_id = open_offer(auto_accept: "0")

    2.times { request_volunteer(offer_id) }

    assert_equal before, @roster.sessions
    assert_equal 1, @roster.swaps.size
    proposal = @roster.swaps.values.fetch(0)
    assert proposal["volunteer"]
    assert_equal "5", proposal["from"]
    assert_equal "1", proposal["to"]
    assert_equal "#{@sat}/Morning", proposal["wanted"]
    assert_nil proposal["offered"]
    assert_equal offer_id, proposal["offer_id"]
    assert_equal %w[offer_swap propose_volunteer], history_actions

    swap_id = @roster.swaps.keys.fetch(0)
    @roster.change("accept_swap", "1", false, id: swap_id)

    assert_equal %w[5 2], seats("#{@sat}/Morning")
    assert_equal %w[5 6], seats("#{@sun}/Morning")
    assert_empty @roster.offers
    assert_empty @roster.swaps
    notice = notice_for("5")
    assert_equal "volunteer", notice["kind"]
    assert_equal "1", notice["with"]
    assert_nil notice["gave"]
    assert_equal "#{@sat}/Morning", notice["took"]
    assert_includes history_actions, "accept_volunteer"
  end

  def test_owner_decline_of_a_volunteer_request_is_silent
    offer_id = open_offer(auto_accept: "0")
    swap_id = request_volunteer(offer_id)

    @roster.change("decline_swap", "1", false, id: swap_id)

    assert_empty @roster.swaps
    assert_equal [offer_id], @roster.offers.keys
    assert_empty @roster.swap_notices
    assert_equal "decline_volunteer", history_actions.last
  end

  def test_volunteer_withdrawing_a_request_notifies_the_owner
    offer_id = open_offer(auto_accept: "0")
    swap_id = request_volunteer(offer_id)

    @roster.change("cancel_swap", "5", false, id: swap_id)

    assert_empty @roster.swaps
    assert_equal [offer_id], @roster.offers.keys
    notice = notice_for("1")
    assert_equal "cancelled_volunteer", notice["kind"]
    assert_equal "#{@sat}/Morning", notice["gave"]
    assert_nil notice["took"]
    assert_equal "cancel_volunteer", history_actions.last
  end

  def test_withdrawing_an_offer_notifies_pending_volunteers
    offer_id = open_offer(auto_accept: "0")
    request_volunteer(offer_id)

    @roster.change("withdraw_offer", "1", false, id: offer_id)

    assert_empty @roster.swaps
    notice = notice_for("5")
    assert_equal "withdrawn_volunteer", notice["kind"]
    assert_equal "#{@sat}/Morning", notice["took"]
  end

  def test_volunteer_request_requires_an_eligible_volunteer
    offer_id = open_offer

    ["1", "2"].each do |actor|
      assert_raises(Discourse::InvalidParameters) { @roster.change("volunteer_offer", actor, false, id: offer_id) }
    end
    @roster.change("block", "5", false, day: @sat, period: "Morning")
    assert_raises(Discourse::InvalidParameters) { @roster.change("volunteer_offer", "5", false, id: offer_id) }
    assert_raises(Discourse::InvalidParameters) { @roster.change("volunteer_offer", "5", false, id: "missing") }
    assert_equal [offer_id], @roster.offers.keys
    assert_empty @roster.swaps
  end

  def test_direct_proposal_requires_acceptance_and_moves_both_shifts
    target = "5|#{@sun}/Morning"
    2.times { @roster.change("propose_swap", "1", false, offered: "#{@sat}/Morning", target: target) }
    assert_equal 1, @roster.swaps.size
    swap_id = @roster.swaps.keys.fetch(0)

    assert_raises(Discourse::InvalidAccess) { @roster.change("cancel_swap", "5", false, id: swap_id) }
    assert_raises(Discourse::InvalidAccess) { @roster.change("decline_swap", "1", false, id: swap_id) }
    assert_raises(Discourse::InvalidAccess) { @roster.change("accept_swap", "1", false, id: swap_id) }

    @roster.change("accept_swap", "5", false, id: swap_id)

    assert_empty @roster.swaps
    assert_equal %w[5 2], seats("#{@sat}/Morning")
    assert_equal %w[1 6], seats("#{@sun}/Morning")
  end

  def test_direct_proposal_decline_is_silent_and_cancel_notifies_the_recipient
    target = "5|#{@sun}/Morning"
    @roster.change("propose_swap", "1", false, offered: "#{@sat}/Morning", target: target)
    swap_id = @roster.swaps.keys.fetch(0)
    @roster.change("decline_swap", "5", false, id: swap_id)
    assert_empty @roster.swaps
    assert_empty @roster.swap_notices

    @roster.change("propose_swap", "1", false, offered: "#{@sat}/Morning", target: target)
    swap_id = @roster.swaps.keys.fetch(0)
    @roster.change("cancel_swap", "1", false, id: swap_id)
    assert_empty @roster.swaps
    assert_equal "cancelled_swap", notice_for("5")["kind"]
  end

  def test_rejecting_an_open_offer_hides_it_without_notifying_the_owner
    offer_id = open_offer(auto_accept: "0")

    2.times { @roster.change("reject_offer", "5", false, id: offer_id) }

    assert @roster.rejected_offer?(offer_id, "5")
    refute @roster.rejected_offer?(offer_id, "3")
    refute @roster.rejected_offer?(offer_id, "1")
    assert_equal [offer_id], @roster.offers.keys
    assert_equal ["5"], @roster.offers.fetch(offer_id)["rejected_by"]
    assert_empty @roster.swap_notices
    assert_equal %w[offer_swap], history_actions
  end

  def test_a_rejected_offer_cannot_be_claimed_or_volunteered_by_that_librarian
    offer_id = open_offer(auto_accept: "0")
    @roster.change("reject_offer", "5", false, id: offer_id)

    assert_raises(Discourse::InvalidParameters) do
      @roster.change("claim_offer", "5", false, id: offer_id, wanted: "#{@sun}/Morning")
    end
    assert_raises(Discourse::InvalidParameters) { @roster.change("volunteer_offer", "5", false, id: offer_id) }
    assert_empty @roster.swaps
    assert_equal [offer_id], @roster.offers.keys
  end

  def test_rejecting_requires_a_member_other_than_the_owner_and_no_pending_request
    offer_id = open_offer(auto_accept: "0")

    assert_raises(Discourse::InvalidAccess) { @roster.change("reject_offer", "1", false, id: offer_id) }
    assert_raises(Discourse::InvalidAccess) { @roster.change("reject_offer", "outside", false, id: offer_id) }
    assert_raises(Discourse::InvalidParameters) { @roster.change("reject_offer", "5", false, id: "missing") }

    request_swap(offer_id)
    assert_raises(Discourse::InvalidParameters) { @roster.change("reject_offer", "5", false, id: offer_id) }
    assert_empty @roster.offers.fetch(offer_id)["rejected_by"] || []
  end

  def test_rejecting_every_actionable_librarian_notifies_the_owner_once
    offer_id = open_offer(auto_accept: "0")
    offer = @roster.offers.fetch(offer_id)
    actionable = @users.keys.select { |id| @roster.offer_actionable_for?(offer, id) }

    assert_equal %w[3 4 5 6], actionable
    refute @roster.offer_actionable_for?(offer, "1")
    refute @roster.offer_actionable_for?(offer, "2")
    assert_raises(Discourse::InvalidParameters) { @roster.change("reject_offer", "2", false, id: offer_id) }

    actionable[0...-1].each { |actor| @roster.change("reject_offer", actor, false, id: offer_id) }
    assert_nil @roster.swap_notices["1"]

    @roster.change("reject_offer", actionable.last, false, id: offer_id)
    notice = notice_for("1")
    assert_equal "offer_exhausted", notice["kind"]
    assert_equal "#{@sat}/Morning", notice["gave"]
    assert_nil notice["took"]
    assert @roster.offers.fetch(offer_id)["exhausted_notified"]

    @roster.change("reject_offer", actionable.last, false, id: offer_id)
    assert_equal 1, @roster.swap_notices["1"].size
  end

  def test_invalid_swap_requests_are_rejected
    assert_raises(Discourse::InvalidParameters) { @roster.change("accept_swap", "1", false, id: "missing") }
    assert_raises(Discourse::InvalidParameters) { @roster.change("claim_offer", "1", false, id: "missing", wanted: "#{@sun}/Morning") }
    assert_raises(Discourse::InvalidAccess) { @roster.change("dismiss_swap_notice", "outside", false, id: "missing") }
    assert_raises(Discourse::InvalidParameters) { @roster.change("offer_swap", "1", false, offered: "#{@sun}/Morning") }
  end

  def test_guests_cannot_swap_or_volunteer
    state = {
      "guests" => { "guest-1" => "River" },
      "sessions" => {
        "#{@sat}/Morning" => { "seats" => [{ "user" => "1" }, {}] },
        "#{@sun}/Morning" => { "seats" => [{ "user" => "guest-1" }, {}] },
      },
    }
    members = { "1" => "user1", "2" => "user2" }
    roster = LibraryRoster.new(state, members, @sat)

    refute roster.swap_possible?("1", "#{@sat}/Morning", "guest-1", "#{@sun}/Morning")
    refute roster.volunteer_possible?("guest-1", "#{@sun}/Morning", "1")
    refute roster.volunteer_possible?("1", "#{@sat}/Morning", "guest-1")
    assert_raises(Discourse::InvalidParameters) { roster.change("offer_swap", "guest-1", false, offered: "#{@sun}/Morning") }
  end
end
