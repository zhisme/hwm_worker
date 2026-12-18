require 'hwm_worker/login'
require 'hwm_worker/work'
require 'helpers/deadline'
require 'helpers/work_time'
require 'models/user'

class Runner
  # Worst case cost of login, navigation and the captcha round trip. If the
  # cooldown sleep would not leave this much, the run cannot finish and is
  # skipped instead of getting SIGTERMed mid-submit.
  #
  # Measured work time after the cooldown sleep sits at 117s p95, 158s max
  # over 170 runs, so 200 keeps margin without skipping runs that would have
  # finished.
  WORK_BUDGET = 200

  def self.call(user:)
    new(user).call
  end

  def call
    wait = WorkTime.wait_time(user.id)
    log_phase('start', "cooldown_wait=#{wait}s work_budget=#{WORK_BUDGET}s")

    gap = wait + WORK_BUDGET - Deadline.left
    if gap.positive?
      if gap < 0.2
        WorkLogger.current.info { "Sleeping for #{gap} to fit budget." }
        sleep gap
        log_phase('slept', "budget_gap=#{gap}s")
      else
        log_phase('skip', "reason=budget cooldown_wait=#{wait}s work_budget=#{WORK_BUDGET}s")
        return
      end
    end

    if wait.positive?
      WorkLogger.current.info { "Sleeping for #{wait}." }
      sleep wait
      log_phase('slept', "cooldown_wait=#{wait}s")
    end

    WorkLogger.current.info { "Try to login with #{user.login}" }
    Login.call(session: session, user: user)
    log_phase('login_done')

    WorkLogger.current.info { "Try to apply for a job with #{user.login}" }
    Work.call(session: session, user: user)
    log_phase('done', 'outcome=applied')
  rescue StandardError => e
    log_phase('done', "outcome=failed error=#{e.class} message=#{e.message.inspect}")
    raise
  end

  private

  attr_reader :session, :user

  ##
  # One greppable line per phase so runs can be compared over time:
  #   run phase=login_done user=test_login elapsed=95s budget_left=525s
  #
  def log_phase(phase, extra = nil)
    WorkLogger.current.info do
      [
        "run phase=#{phase} user=#{user.login}",
        "elapsed=#{Deadline.elapsed}s budget_left=#{Deadline.left_for_log}",
        extra,
      ].compact.join(' ')
    end
  end

  def initialize(user)
    session_mode = SECRETS['capybara']['session'].to_sym || :selenium_chrome_headless

    @session = Capybara::Session.new(session_mode)
    @user = user
  end
end
