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
end
