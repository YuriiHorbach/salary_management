# frozen_string_literal: true

require 'rails_helper'
require 'csv'

RSpec.describe Reports::EmployeeEarningsCsvExporter do
  let(:bom) { Reports::CsvFormatting::BOM }

  let(:result) do
    {
      period: Date.new(2025, 5, 1),
      columns: [
        { key: ['Автопарк'], department_name: 'Автопарк', label: 'Автопарк' },
        { key: ['Ферма'], department_name: 'Ферма', label: 'Ферма' }
      ],
      rows: [
        {
          employee_id: 1,
          id_code: '1234567890',
          full_name: 'Петренко Іван Іванович',
          total_salary: 1750.0,
          earnings: {
            ['Автопарк'] => 250.0,
            ['Ферма'] => 1500.0
          }
        },
        {
          employee_id: 2,
          id_code: '0987654321',
          full_name: 'Іваненко Марія Петрівна',
          total_salary: 0.0,
          earnings: {}
        }
      ],
      totals: { salary: 1750.0 }
    }
  end

  def parse(csv)
    CSV.parse(csv.delete_prefix(bom), col_sep: ';')
  end

  it 'starts the document with the BOM' do
    expect(described_class.new(result).call).to start_with(bom)
  end

  it 'renders the fixed headers followed by the dynamic department columns' do
    headers = parse(described_class.new(result).call).first

    expect(headers).to eq(
      [
        I18n.t('reports.earnings.id_code'),
        I18n.t('reports.earnings.full_name'),
        I18n.t('reports.earnings.total_salary'),
        'Автопарк',
        'Ферма'
      ]
    )
  end

  it 'renders one row per employee with the total and per-department amounts' do
    rows = parse(described_class.new(result).call)

    expect(rows[1]).to eq(
      ['1234567890', 'Петренко Іван Іванович', '1750,00', '250,00', '1500,00']
    )
    expect(rows[2]).to eq(
      ['0987654321', 'Іваненко Марія Петрівна', '0,00', '0,00', '0,00']
    )
  end

  it 'renders a totals row after the employee rows' do
    rows = parse(described_class.new(result).call)

    expect(rows.last).to eq([I18n.t('reports.earnings.total'), '', '1750,00', '', ''])
  end

  it 'omits the totals row when there are no rows' do
    empty = result.merge(rows: [], totals: { salary: 0.0 })

    expect(parse(described_class.new(empty).call).size).to eq(1)
  end
end
