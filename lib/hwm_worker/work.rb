require 'config/urls'
require 'helpers/captcha/main'
require 'helpers/deadline'
require 'helpers/file_base'
require 'hwm_worker/hunt'
require 'hwm_worker/inventory_check'

##
# Find available work
#
module Work
  extend self

  HOUR = 60 * 60
  MAX_APPLY_ATTEMPTS = 2

  # A penalty-free streak lasts 9 applications, so the hour the server starts
  # cutting the wage is the hour to win a battle. Only the worker hunts, and
  # only when the wage line already shows the penalty, so this is the only
  # bound on mirror wear.
  MAX_HUNTS_PER_DAY = 4

  # Login + captcha already eat most of the run on slow days; a hunt is one
  # map visit and a battle report, so it only starts with this much left.
  HUNT_BUDGET = 120

  class NoAvailableWork < StandardError; end
  class CannotApplyForJobError < StandardError; end
  class NotAppliedForJobError < StandardError; end
  class AppliedTooEarlyError < StandardError; end

  WORK_URL = "#{HEROESWM_URL}/map.php".freeze

  # The facility page renders one of these once the character holds the job, so
  # any of them proves the submit landed. Locale of the page follows the account
  # language, hence both the English and Russian wording.
  EMPLOYED_MARKERS = [
    'You are already employed.',
    'Вы уже устроены.',
  ].freeze

  EMPLOYED_PATTERN = Regexp.union(EMPLOYED_MARKERS).freeze

  # Rejection: the submit reached the server before the hourly cooldown was
  # over, so no job was taken and this hour earns nothing.
  TOO_EARLY_MARKER = 'Прошло меньше часа с последнего устройства на работу. Ждите.'.freeze

  WORKAHOLIC_MARKER = 'штраф трудоголика'.freeze

  def call(session:, user:)
    attempt = 1
    begin
      find_work(session)
      penalty = warn_workaholic(session, user) if attempt == 1
      apply_work(session, user)
      hunt_for_penalty(session, user) if penalty
    rescue NotAppliedForJobError
      raise if attempt >= MAX_APPLY_ATTEMPTS || Deadline.exceeded?

      attempt += 1
      WorkLogger.current.info do
        "apply retry user=#{user.login} attempt=#{attempt} budget_left=#{Deadline.left_for_log}"
      end
      retry
    end
  end

  private

  def warn_workaholic(session, user)
    penalty = session.find('b', text: WORKAHOLIC_MARKER)
    coefficient = penalty.text[/\*([\d.]+)/, 1] || 'unknown'
    message = "#{user.login} has the workaholic penalty, wage is x#{coefficient} until a battle is won"
    WorkLogger.current.warn { message }
    Rollbar.warning(message)
    coefficient
  rescue Capybara::ElementNotFound
    nil
  end

  ##
  # Runs after the job is taken and its cooldown is written, so a hunt failure
  # can never cost the paid application.
  #
  def hunt_for_penalty(session, user)
    if Deadline.left < HUNT_BUDGET
      WorkLogger.current.info { "hunt skipped user=#{user.login} reason=budget" }
      return
    end

    InventoryCheck.call(session: session, user: user)

    attempt = FileBase.register_hunt(user.id)
    if attempt > MAX_HUNTS_PER_DAY
      WorkLogger.current.info { "hunt skipped user=#{user.login} reason=daily_cap hunts=#{attempt - 1}" }
      return
    end

    WorkLogger.current.info do
      "hunt started user=#{user.login} reason=workaholic_penalty attempt=#{attempt} budget_left=#{Deadline.left_for_log}"
    end
    Hunt.call(session: session, user: user)
  rescue StandardError => e
    message = "hunt after workaholic penalty failed user=#{user.login} error=#{e.class} message=#{e.message}"
    WorkLogger.current.warn { message }
    Rollbar.warning(message)
  end

  def apply_work(session, user)
    captcha_el = session.find('[name="work"] img.getjob_capcha')

    WorkLogger.current.info { "apply user=#{user.login} branch=captcha budget_left=#{Deadline.left_for_log}" }
    apply_work_with_captcha(session, user, captcha_el)
  rescue Capybara::ElementNotFound
    WorkLogger.current.info { "apply user=#{user.login} branch=manual budget_left=#{Deadline.left_for_log}" }
    apply_work_without_captcha(session, user)
  end

  def apply_work_without_captcha(session, user)
    session.find('input.getjob_submitBtn').click
    assert_employed(session, user)
    WorkLogger.current.info { "#{user.login} successfully applied for a job. Wait hour." }
    log_gold(session, user)
    log_interval(user)
    Rollbar.info("#{user.login} successfully applied for a job.")
    FileBase.write_last_work(user.id)
  rescue Capybara::ElementNotFound => e
    raise CannotApplyForJobError, "Cannot apply for job (manual): #{e.message}"
  end

  def apply_work_with_captcha(session, user, captcha_el)
    solved_captcha = Captcha::Main.call(image_url: captcha_el[:src])

    session.find('#code').click
    session.find('#code').fill_in(with: solved_captcha)

    session.find('.getjob_submitBtn').click

    assert_employed(session, user)
    report_good_captcha
    WorkLogger.current.info { "#{user.login} successfully applied for a job. Wait hour." }
    log_gold(session, user)
    log_interval(user)
    Rollbar.info("#{user.login} successfully applied for a job.")
    FileBase.write_last_work(user.id)
  rescue NotAppliedForJobError
    report_bad_captcha
    raise
  rescue Capybara::ElementNotFound => e
    raise CannotApplyForJobError, "Cannot apply for job (with captcha): #{e.message}"
  end

  def report_bad_captcha
    report_captcha(:report_bad)
  end

  def report_good_captcha
    report_captcha(:report_good)
  end

  def report_captcha(action)
    captcha_id = Captcha::Request.last_captcha_id
    Captcha::Request.public_send(action, captcha_id)
    WorkLogger.current.info { "captcha #{action} sent id=#{captcha_id}" }
  rescue StandardError => e
    WorkLogger.current.info { "captcha #{action} failed id=#{captcha_id} error=#{e.class}" }
  end

  ##
  # A submit that silently fails (wrong captcha, cooldown not over yet) still
  # renders the facility page, so only the employed marker proves the job was
  # taken. Without it nothing must be written to FileBase, otherwise the next
  # run waits an hour for a job it never got.
  #
  def assert_employed(session, user)
    # One waiting matcher for all wordings, so a missing marker costs a single
    # Capybara wait instead of one per variant.
    return if session.has_text?(EMPLOYED_PATTERN)

    # No wait here: the page is already loaded, this only reads which rejection
    # it carries.
    if session.has_text?(TOO_EARLY_MARKER, wait: 0)
      raise AppliedTooEarlyError,
            "#{user.login} submitted before the cooldown was over, no job taken"
    end

    WorkLogger.current.warn do
      "#{user.login} was not employed after submit #{page_snapshot(session)}"
    end
    raise NotAppliedForJobError, "#{user.login} was not employed after submit, marker text missing"
  end

  def page_snapshot(session)
    text = session.text.to_s.gsub(/\s+/, ' ').strip[0, 200]
    "url=#{session.current_url} title=#{session.title.inspect} text=#{text.inspect}"
  end

  ##
  # Gap between this application and the previous one. Should sit just above
  # HOUR; a much larger gap means an hourly run was skipped or failed.
  #
  def log_interval(user)
    last_work = FileBase.last_work(user.id)

    if last_work.nil?
      WorkLogger.current.info { "applied user=#{user.login} interval=none" }
      return
    end

    interval = Time.now.to_i - last_work.to_i
    WorkLogger.current.info do
      "applied user=#{user.login} interval=#{interval}s over_cooldown=#{interval - HOUR}s"
    end
  end

  def log_gold(session, user)
    gold_text = session.find('img[hwm_label="Золото"] + span').text(:all)
    WorkLogger.current.info { "#{user.login} current gold: #{gold_text}" }
  rescue Capybara::ElementNotFound
    WorkLogger.current.info { "#{user.login} could not parse gold amount" }
  end

  def find_work(session)
    session.visit(WORK_URL)
    jobs_table = session.find('table.wb', match: :first)
    work_link = jobs_table.first('tr td:last-child a', text: '»»»', minimum: 0)
    raise NoAvailableWork, 'no facility on the map has a free post this hour' if work_link.nil?

    work_link.click
  rescue Capybara::ElementNotFound
    WorkLogger.current.warn do
      "work map missing table.wb #{page_snapshot(session)}"
    end
    raise
  rescue Selenium::WebDriver::Error::ElementNotInteractableError
    raise NoAvailableWork
  end
end
