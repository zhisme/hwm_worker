# frozen_string_literal: true

require 'config/urls'
require 'helpers/work_logger'

##
# Do auto hunt
#
module Hunt
  extend self

  class AutoItemNotFound < StandardError; end
  class AutoHuntBroken < StandardError; end

  HUNT_URL = "#{HEROESWM_URL}/map.php".freeze
  AUTO_BUTTON_TEXT = 'Автобой'.freeze

  # The battle report wording follows the account language, so both locales.
  # The report lists both sides; which block carries the login decides the win.
  WIN_MARKERS = ['Победившая сторона', 'Winning side'].freeze
  LOSS_MARKERS = ['Проигравшая сторона', 'Losing side'].freeze
  REPORT_MARKERS = Regexp.union(WIN_MARKERS + LOSS_MARKERS)

  # Skill gained is rendered next to the word, as "+0.34 умения" or
  # "skill: 0.34". Either order appears depending on the report layout.
  SKILL_AFTER = /(?:умени[а-яё]*|skill)\s*:?\s*\+?(\d+(?:[.,]\d+)?)/i
  SKILL_BEFORE = /\+?(\d+(?:[.,]\d+)?)\s*(?:умени[а-яё]*|skill)/i

  # The workaholic penalty is cleared by a win worth 0.5 skill; below that the
  # game credits one penalty-free job per 0.05 skill.
  QUALIFYING_SKILL = 0.5
  SKILL_PER_JOB = 0.05

  # The battle report replaces the page once the submit lands. Unknown report
  # markup must not hang the run, so this is the longest we wait for it.
  REPORT_WAIT = 30

  def call(session:, user:)
    start_hunt(session, user)
  end

  ##
  # Summarises a battle report page text.
  #
  def result(text, login:)
    winner_block = block_after(text, WIN_MARKERS, LOSS_MARKERS)
    loser_block = block_after(text, LOSS_MARKERS, WIN_MARKERS)

    outcome = if winner_block && mentions?(winner_block, login)
                'win'
              elsif loser_block && mentions?(loser_block, login)
                'loss'
              else
                'unknown'
              end

    skill = outcome == 'win' ? parse_skill(winner_block) : nil
    credits = (skill / SKILL_PER_JOB + 1e-6).floor if skill

    {
      outcome: outcome,
      skill: skill,
      qualifies: outcome == 'win' && !skill.nil? && skill >= QUALIFYING_SKILL,
      credits: credits,
    }
  end

  private

  def block_after(text, starts, ends)
    match = Regexp.union(starts).match(text)
    return nil unless match

    rest = text[match.end(0)..]
    stop = Regexp.union(ends).match(rest)
    stop ? rest[0...stop.begin(0)] : rest
  end

  def mentions?(text, login)
    Regexp.new("(?<![[:word:]-])#{Regexp.escape(login)}(?![[:word:]-])").match?(text)
  end

  def parse_skill(text)
    raw = text[SKILL_AFTER, 1] || text[SKILL_BEFORE, 1]
    raw&.tr(',', '.')&.to_f
  end

  def start_hunt(session, user)
    session.visit(HUNT_URL)
    selector = '#neut_right_block > div.map_buttons_container > div[hint]'
    buttons = session.all(selector)
    hunt_link = buttons.find { |button| button[:hint] == AUTO_BUTTON_TEXT }
    raise AutoHuntBroken, "autobattle button missing, hints=#{buttons.map { |b| b[:hint] }.inspect}" unless hunt_link

    hunt_link.click
    sleep 15
    session.find('form > input[type=submit]').click
    log_result(session, user)
  rescue Selenium::WebDriver::Error::ElementNotInteractableError, Capybara::ElementNotFound
    raise AutoItemNotFound
  end

  def log_result(session, user)
    session.has_text?(REPORT_MARKERS, wait: REPORT_WAIT)
    summary = result(session.text, login: user.login)

    if summary[:outcome] == 'unknown'
      WorkLogger.current.warn { "autohunt report unknown user=#{user.login} #{page_snapshot(session)}" }
    end

    WorkLogger.current.info do
      "autohunt user=#{user.login} result=#{summary[:outcome]} " \
        "skill=#{summary[:skill] || 'unknown'} qualifies=#{summary[:qualifies]} " \
        "credits=#{summary[:credits] || 'unknown'}"
    end
    Rollbar.info("#{user.login} performed an autohunt.")
    summary
  end

  def page_snapshot(session)
    text = session.text.to_s.gsub(/\s+/, ' ').strip[0, 500]
    "url=#{session.current_url} title=#{session.title.inspect} text=#{text.inspect}"
  end
end
