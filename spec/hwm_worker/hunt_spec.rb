require 'spec_helper'
require 'hwm_worker/hunt'

RSpec.describe Hunt do
  describe '.result' do
    it 'reads a qualifying win from the real report wording' do
      text = <<~TEXT
        Автобой
        17-03: username1[8] vs Лесные шаманы (16) (Просмотреть бой)
        Победившая сторона:
        username1 получает 800 опыта, +3 очка ГО, 222 золота и 1 умение.
        Проигравшая сторона:
        Лесные шаманы
      TEXT

      summary = described_class.result(text, login: 'username1')

      expect(summary).to eq(outcome: 'win', skill: 1.0, qualifies: true, credits: 20)
    end

    it 'marks a win below the clearing threshold as non-qualifying' do
      text = <<~TEXT
        Победившая сторона:
        username1 получает 800 опыта и 0.3 умения.
        Проигравшая сторона:
        Лесные шаманы
      TEXT

      summary = described_class.result(text, login: 'username1')

      expect(summary).to eq(outcome: 'win', skill: 0.3, qualifies: false, credits: 6)
    end

    it 'reads a loss and ignores the winner reward' do
      text = <<~TEXT
        Победившая сторона:
        Лесные шаманы получает 800 опыта и 1 умение.
        Проигравшая сторона:
        username1
      TEXT

      summary = described_class.result(text, login: 'username1')

      expect(summary).to eq(outcome: 'loss', skill: nil, qualifies: false, credits: nil)
    end

    it 'reads the English wording' do
      text = <<~TEXT
        Winning side:
        username1 gets 0.55 skill.
        Losing side:
        Forest shamans
      TEXT

      summary = described_class.result(text, login: 'username1')

      expect(summary).to eq(outcome: 'win', skill: 0.55, qualifies: true, credits: 11)
    end

    it 'reads a decimal comma' do
      text = <<~TEXT
        Победившая сторона:
        username1 получает 0,45 умения.
        Проигравшая сторона:
        Лесные шаманы
      TEXT

      summary = described_class.result(text, login: 'username1')

      expect(summary[:skill]).to eq(0.45)
      expect(summary[:qualifies]).to be(false)
      expect(summary[:credits]).to eq(9)
    end

    it 'reports unknown when the page carries no battle report' do
      summary = described_class.result('Location: Rogues Wood', login: 'username1')

      expect(summary).to eq(outcome: 'unknown', skill: nil, qualifies: false, credits: nil)
    end

    it 'reports unknown when neither side names the login' do
      text = <<~TEXT
        Победившая сторона:
        Лесные шаманы получает 1 умение.
        Проигравшая сторона:
        Другие герои
      TEXT

      summary = described_class.result(text, login: 'username1')

      expect(summary).to eq(outcome: 'unknown', skill: nil, qualifies: false, credits: nil)
    end
  end

  describe 'log_result' do
    let(:user) { instance_double('User', login: 'username1') }
    let(:logged_lines) { [] }
    let(:logger) do
      lines = logged_lines
      Class.new do
        define_method(:info) { |message = nil, &block| lines << (block ? block.call : message) }
        alias_method :warn, :info
      end.new
    end

    before do
      allow(WorkLogger).to receive(:current).and_return(logger)
      allow(Rollbar).to receive(:info)
    end

    it 'logs the page snapshot when the report is unparsable' do
      session = double(
        'session',
        has_text?: false,
        text: 'Location: Rogues Wood',
        current_url: 'https://www.heroeswm.ru/map.php',
        title: 'Map'
      )

      summary = described_class.send(:log_result, session, user)

      expect(summary[:outcome]).to eq('unknown')
      expect(logged_lines).to include(
        a_string_including(
          'autohunt report unknown user=username1',
          'url=https://www.heroeswm.ru/map.php',
          'title="Map"',
          'text="Location: Rogues Wood"'
        )
      )
    end
  end

  describe 'start_hunt' do
    let(:user) { instance_double('User', login: 'username1') }
    let(:skip_button) { double('button', '[]': 'Пройти мимо', click: true) }
    let(:auto_button) { double('button', '[]': Hunt::AUTO_BUTTON_TEXT, click: true) }
    let(:submit) { double('submit', click: true) }

    before do
      allow(described_class).to receive(:sleep)
      allow(described_class).to receive(:log_result)
    end

    it 'clicks the autobattle button by hint even when it is not the second one' do
      session = double('session', visit: true, all: [skip_button, auto_button], find: submit)

      expect(auto_button).to receive(:click)
      expect(skip_button).not_to receive(:click)

      described_class.send(:start_hunt, session, user)
    end

    it 'raises with the hints found when autobattle is absent' do
      session = double('session', visit: true, all: [skip_button], find: submit)

      expect { described_class.send(:start_hunt, session, user) }
        .to raise_error(Hunt::AutoHuntBroken, /hints=\["Пройти мимо"\]/)
    end
  end
end
