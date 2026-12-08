# frozen_string_literal: true

require 'rails_helper'
require 'csv'

FULLY_POPULATED_ROW = [
  '1234567890', 'Б99', '1-Б99', 'Бригада X', 'Відділ X', 'Петренко Іван Testovich',
  '1000,00', '0,00', '50,00', '950,00',
  '300,00', '54,00', '15,00',
  '300,00', '54,00', '15,00',
  '1300,00', '0,00', '65,00', '1600,00', '54,00', '80,00', '1466,00', '01'
].freeze

RSpec.shared_context 'with a fully populated employee' do
  let(:department) { create(:department, name: 'Відділ X') }
  let(:brigade) { create(:territory_sign, name: 'Бригада X') }
  let(:employee) do
    create(:employee, id_code: '1234567890', first_name: 'Іван', last_name: 'Петренко',
                      page_number: '1-Б99', territory_sign: brigade, children_count: 0)
  end
  let(:rows) { Nokogiri::HTML(response.body).css('table tbody tr') }
  let!(:salary) do
    create(:salary, employee: employee, department: department, amount_cents: 100_000,
                    income_tax_cents: 18_000, military_tax_cents: 5_000, net_amount_cents: 77_000)
  end

  before do
    create(:account_book, employee: employee, code: 'Б99')
    create(:department_employee, employee: employee, department: department)
    create(:vacation, employee: employee, vacation_amount_cents: 30_000, income_tax_cents: 5_400,
                      military_tax_cents: 1_500, net_amount_cents: 23_100)
    create(:sick_day, employee: employee, pfu_amount_cents: 20_000,
                      enterprise_amount_cents: 10_000, period: Date.current)
    get detailed_reports_path
  end
end

RSpec.describe 'Reports', type: :request do
  include ActiveJob::TestHelper

  let(:user) { create(:user) }
  let(:employee) { create(:employee, children_count: 0) }
  let!(:salary) { create(:salary, employee: employee, amount_cents: 300_000) }

  before do
    sign_in user
    ActiveJob::Base.queue_adapter = :test
  end

  describe 'GET /reports' do
    it 'renders money values without currency symbols' do
      get reports_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('3000,00')
      expect(response.body).not_to include('$3000,00', '₴3000,00', '3000,00 ₴')
    end

    it 'renders a 4-DF export form with a separate period selector' do
      get reports_path

      form = Nokogiri::HTML(response.body).at_css('form[action*="/reports/four_df.csv"]')
      period_input = form&.at_css('input[name="period"][type="month"]')

      expect(form).to be_present
      expect(period_input).to be_present
      expect(form['data-turbo']).to eq('false')
    end

    it 'keeps the active filters as hidden fields in the 4-DF export form' do
      get reports_path(q: { by_year: Date.current.year, by_department: 7 })

      form = Nokogiri::HTML(response.body).at_css('form[action*="/reports/four_df.csv"]')

      expect(form.at_css('input[name="q[by_year]"]')['value']).to eq(Date.current.year.to_s)
      expect(form.at_css('input[name="q[by_department]"]')['value']).to eq('7')
    end

    it 'defaults the 4-DF export period to the current working month' do
      user.update!(current_working_month: Date.new(2025, 5, 1))

      get reports_path

      form = Nokogiri::HTML(response.body).at_css('form[action*="/reports/four_df.csv"]')
      input = form.at_css('input[name="period"]')

      expect(input['value']).to eq('2025-05')
    end

    context 'when two departments contain salaries with the same amount' do
      let!(:salary) { nil } # disable the shared salary so the footer is deterministic
      let(:first_department) { create(:department, name: 'Відділ C1 A') }
      let(:second_department) { create(:department, name: 'Відділ C1 B') }

      before do
        create(:salary, employee: create(:employee), department: first_department,
                        amount_cents: 100_000, income_tax_cents: 18_000,
                        military_tax_cents: 5_000, net_amount_cents: 77_000)
        create(:salary, employee: create(:employee), department: second_department,
                        amount_cents: 100_000, income_tax_cents: 18_000,
                        military_tax_cents: 5_000, net_amount_cents: 77_000)
      end

      it 'renders a footer total equal to the sum of the department rows' do
        get reports_path

        doc = Nokogiri::HTML(response.body)
        department_totals = doc.css('table tbody tr').map do |row|
          row.css('td').drop(1).map { |cell| money_value(cell.text) }
        end
        footer_totals = doc.css('table tfoot td').map { |cell| money_value(cell.text) }

        expect(department_totals.size).to eq(2)
        expect(footer_totals).to eq(department_totals.transpose.map(&:sum))
        expect(footer_totals.first).to eq(2_000.0)
      end
    end
  end

  def money_value(text)
    text.gsub(/[^\d,]/, '').tr(',', '.').to_f
  end

  describe 'GET /reports/summary' do
    it 'returns a successful response' do
      get summary_reports_path

      expect(response).to have_http_status(:ok)
    end

    it 'returns aggregated summary data' do
      get summary_reports_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t('reports.summary_columns.total_income'))
      expect(response.body).to include(I18n.t('reports.summary_columns.total_tax'))
    end

    it 'splits the first column into separate Brigade and Book headers' do
      get summary_reports_path

      doc = Nokogiri::HTML(response.body)
      headers = doc.css('table thead tr').first.css('th').map { |th| th.text.strip }

      expect(headers.first).to eq(I18n.t('reports.summary.brigade'))
      expect(headers.second).to eq(I18n.t('reports.summary.book'))
      expect(headers).not_to include("#{I18n.t('reports.summary.brigade')} / #{I18n.t('reports.summary.book')}")
    end

    it 'renders one header cell per table column' do
      get summary_reports_path

      doc = Nokogiri::HTML(response.body)
      header_cells = doc.css('table thead tr').first.css('th').size
      first_data_cells = doc.css('table tbody tr').first.css('td').size

      expect(header_cells).to eq(Reports::SalarySummaryQuery::COLUMN_KEYS.size + 2)
      expect(first_data_cells).to eq(header_cells)
    end

    it 'renders the general totals as the last three columns' do
      get summary_reports_path

      headers = Nokogiri::HTML(response.body).css('table thead tr').first.css('th').map { |th| th.text.strip }

      expect(headers.last(3)).to eq(
        %w[total_income total_tax total_military].map { |key| I18n.t("reports.summary_columns.#{key}") }
      )
    end

    describe 'CSV export button' do
      it 'renders a link to the summary CSV export with the green Tailwind classes' do
        get summary_reports_path

        doc = Nokogiri::HTML(response.body)
        link = doc.at_css('a[href*="/reports/summary.csv"]')

        expect(link).to be_present
        expect(link.text.strip).to eq(I18n.t('reports.summary.export_csv'))
        expect(link['class']).to include('bg-green-600', 'hover:bg-green-700', 'text-white',
                                         'text-sm', 'font-bold', 'py-2', 'px-4', 'rounded')
        expect(link['data-turbo']).to eq('false')
      end

      it 'keeps the selected period in the summary CSV export link' do
        get summary_reports_path, params: { period: '2025-05' }

        doc = Nokogiri::HTML(response.body)
        href = doc.at_css('a[href*="/reports/summary.csv"]')['href']

        expect(href).to include('period=2025-05')
      end

      it 'renders a period filter on the summary report' do
        get summary_reports_path, params: { period: '2025-05' }

        period_input = Nokogiri::HTML(response.body).at_css('input[name="period"]')

        expect(period_input).to be_present
        expect(period_input['value']).to eq('2025-05')
      end
    end

    context 'when requesting CSV' do
      it 'returns a CSV attachment response named after the report period' do
        get summary_reports_path(format: :csv)

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq('text/csv')
        expect(response.headers['Content-Disposition']).to include('attachment')
        expect(response.headers['Content-Disposition'])
          .to include("summary-#{Date.current.strftime('%Y-%m')}.csv")
      end

      it 'names the export file after the selected period' do
        get summary_reports_path(format: :csv), params: { period: '2025-05' }

        expect(response.headers['Content-Disposition']).to include('summary-2025-05.csv')
      end

      it 'renders a parseable CSV document' do
        get summary_reports_path(format: :csv)

        rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')

        expect(rows).to be_an(Array)
        expect(rows.first).to be_present
        expect(rows.first.first(2)).to eq([I18n.t('reports.csv.brigade'), I18n.t('reports.csv.book')])
        expect(rows.last.first).to eq(I18n.t('reports.csv.total'))
      end

      it 'keeps the html behavior untouched when no format is given' do
        get summary_reports_path

        expect(response.media_type).to eq('text/html')
      end
    end
  end

  describe 'GET /reports/four_df' do
    it 'returns a CSV attachment named after the 4-DF form' do
      get four_df_reports_path

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/csv')
      expect(response.headers['Content-Disposition']).to include('attachment')
      expect(response.headers['Content-Disposition']).to include("4df-#{Date.current}.csv")
    end

    it 'names the export file after the selected period' do
      get four_df_reports_path(format: :csv, period: '2025-05')

      expect(response.headers['Content-Disposition']).to include('4df-2025-05.csv')
    end

    it 'scopes the export to the selected period' do
      salary.update!(period: Date.new(2025, 5, 1), paid_on: Date.new(2025, 5, 1))
      create(:salary, employee: employee, amount_cents: 400_000,
                      period: Date.new(2025, 6, 1), paid_on: Date.new(2025, 6, 1))

      get four_df_reports_path(format: :csv, period: '2025-05')

      rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')

      expect(rows.size).to eq(2)
      expect(rows.last[1]).to eq('3000,00')
    end

    it 'renders the 25 M.E.Doc headers as the first row' do
      get four_df_reports_path

      rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')

      expect(rows.first.size).to eq(25)
      expect(rows.first.first).to eq('TIN,C,10')
      expect(rows.first.last).to eq('R3_OZN,N,1,0')
    end

    it 'exports one aggregated row per employee with comma money formatting' do
      get four_df_reports_path

      rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')
      data_row = rows.last

      expect(rows.size).to eq(2)
      expect(data_row[0]).to eq(employee.id_code)
      expect(data_row[1]).to eq('3000,00')
      expect(data_row[7]).to eq('101')
    end

    it 'respects the year filter of the general report' do
      get four_df_reports_path(q: { by_year: Date.current.year + 1 })

      rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')

      expect(rows.size).to eq(1)
    end

    it 'exports money cells that equal the detailed report totals' do
      create(:vacation, employee: employee, vacation_amount_cents: 100_000,
                        income_tax_cents: 18_000, military_tax_cents: 5_000, net_amount_cents: 77_000)
      create(:sick_day, employee: employee, pfu_amount_cents: 20_000,
                        enterprise_amount_cents: 10_000, period: Date.current)

      get four_df_reports_path

      rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')
      data_row = rows.last
      detailed = Reports::EmployeeDetailedQuery.new.call[:employees]
                                               .find { |row| row[:employee_id] == employee.id }
      to_cents = ->(cell) { (cell.tr(',', '.').to_f * 100).round }

      expect(to_cents.call(data_row[1])).to eq((detailed[:total_income] * 100).round)   # S_NAR/S_DOX
      expect(to_cents.call(data_row[3])).to eq((detailed[:total_tax] * 100).round)      # S_TAXN/S_TAXP
      expect(to_cents.call(data_row[5])).to eq((detailed[:total_military] * 100).round) # A051/A05
    end

    it 'fills OZN_PILG from the employee benefit flags in the database' do
      employee.update!(children_count: 3)

      get four_df_reports_path

      rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')

      expect(rows.last[10]).to eq('4')
    end
  end

  describe 'GET /reports/detailed' do
    it 'returns a successful response' do
      get detailed_reports_path

      expect(response).to have_http_status(:ok)
    end

    it 'renders the detailed report table' do
      get detailed_reports_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t('reports.detailed_columns.id_code'))
      expect(response.body).to include(I18n.t('reports.detailed_columns.full_name'))
      expect(response.body).to include('detailed_report_table')
    end

    it 'renders a blank tax benefit cell when no benefit was applied' do
      high_income_employee = create(:employee, id_code: '7777777777')
      create(:salary, employee: high_income_employee, amount_cents: 500_000)

      get detailed_reports_path

      row = Nokogiri::HTML(response.body).css('table tbody tr').find do |tr|
        tr.css('td').first&.text&.strip == '7777777777'
      end

      expect(row).to be_present
      expect(row.css('td').last.text.strip).to eq('')
    end

    it 'links the employee ID code to their salary page' do
      get detailed_reports_path

      link = Nokogiri::HTML(response.body).at_css("a[href='#{employee_salaries_path(employee)}']")

      expect(link).to be_present
      expect(link.text.strip).to eq(employee.id_code)
      expect(link['data-turbo-frame']).to eq('_top')
    end

    it 'filters by brigade' do
      get detailed_reports_path, params: { brigade: employee.territory_info }

      expect(response).to have_http_status(:ok)
    end

    it 'filters by date range' do
      get detailed_reports_path,
          params: { date_from: Date.current.beginning_of_month, date_to: Date.current.end_of_month }

      expect(response).to have_http_status(:ok)
    end

    it 'filters by the applied tax benefit code' do
      child = create(:employee, id_code: '5555555555', children_count: 2)
      create(:salary, employee: child, amount_cents: 200_000)

      get detailed_reports_path(benefit: '04')

      ids = Nokogiri::HTML(response.body)
                    .css('table tbody tr')
                    .select { |row| row.css('td').size == Reports::EmployeeDetailedQuery::COLUMN_LABELS.size }
                    .map { |row| row.css('td').first.text.strip }

      expect(ids).to contain_exactly('5555555555')
    end

    describe 'month period filter' do
      def detailed_report_row(id_code)
        Nokogiri::HTML(response.body).css('table tbody tr').find do |row|
          row.css('td').first&.text&.strip == id_code.to_s
        end
      end

      def detailed_report_base_salary(id_code)
        detailed_report_row(id_code).css('td')[6].text.strip
      end

      before do
        create(:employee_period_income, employee: employee, period: Date.new(2025, 5, 1),
                                        income_type: 'salary', gross_cents: 100_000)
        create(:employee_period_income, employee: employee, period: Date.new(2025, 6, 1),
                                        income_type: 'salary', gross_cents: 200_000)
      end

      it 'renders a month selector' do
        get detailed_reports_path

        input = Nokogiri::HTML(response.body)
                        .at_css('form[action="/reports/detailed"] input[name="period"][type="month"]')

        expect(input).to be_present
      end

      it 'defaults the month selector and the amounts to the current working month' do
        user.update!(current_working_month: Date.new(2025, 5, 1))

        get detailed_reports_path

        input = Nokogiri::HTML(response.body)
                        .at_css('form[action="/reports/detailed"] input[name="period"]')

        expect(input['value']).to eq('2025-05')
        expect(detailed_report_base_salary(employee.id_code)).to eq('1000,00')
      end

      it 'uses an explicit period instead of the current working month' do
        user.update!(current_working_month: Date.new(2025, 5, 1))

        get detailed_reports_path(period: '2025-06')

        input = Nokogiri::HTML(response.body)
                        .at_css('form[action="/reports/detailed"] input[name="period"]')

        expect(input['value']).to eq('2025-06')
        expect(detailed_report_base_salary(employee.id_code)).to eq('2000,00')
      end

      it 'keeps a date range working when no month period is selected' do
        get detailed_reports_path(date_from: '2025-05-01', date_to: '2025-06-30')

        expect(detailed_report_base_salary(employee.id_code)).to eq('3000,00')
      end

      it 'prefers an explicit date range over the month filter' do
        get detailed_reports_path(period: '2025-06', date_from: '2025-05-01', date_to: '2025-06-30')

        month_input = Nokogiri::HTML(response.body)
                              .at_css('form[action="/reports/detailed"] input[name="period"]')

        expect(month_input['value']).to be_blank
        expect(detailed_report_base_salary(employee.id_code)).to eq('3000,00')
      end

      it 'ignores an invalid month value and falls back to the current working month' do
        user.update!(current_working_month: Date.new(2025, 5, 1))

        get detailed_reports_path(period: 'not-a-month')

        expect(response).to have_http_status(:ok)
        expect(detailed_report_base_salary(employee.id_code)).to eq('1000,00')
      end

      it 'keeps the from/to date inputs next to the month filter' do
        get detailed_reports_path

        form = Nokogiri::HTML(response.body).at_css('form[action="/reports/detailed"]')

        expect(form.at_css('input[name="date_from"][type="date"]')).to be_present
        expect(form.at_css('input[name="date_to"][type="date"]')).to be_present
        expect(form.at_css('input[name="period"][type="month"]')).to be_present
      end
    end

    it 'filters by a multi-word full name' do
      get detailed_reports_path(employee_search: "#{employee.last_name} #{employee.first_name}")

      ids = Nokogiri::HTML(response.body)
                    .css('table tbody tr')
                    .select { |row| row.css('td').size == Reports::EmployeeDetailedQuery::COLUMN_LABELS.size }
                    .map { |row| row.css('td').first.text.strip }

      expect(ids).to contain_exactly(employee.id_code)
    end

    describe 'position filter' do
      let(:filter_department) { create(:department, name: 'Відділ Посад') }
      let(:engineer_position) { create(:position, department: filter_department, position_name: 'Інженер') }
      let(:manager_position) { create(:position, department: filter_department, position_name: 'Менеджер') }
      let(:engineer) do
        create(:employee, id_code: '3333333333', first_name: 'Інженер', last_name: 'Працівник')
      end
      let(:manager) do
        create(:employee, id_code: '4444444444', first_name: 'Менеджер', last_name: 'Працівник')
      end

      def position_filter_report_ids
        rows = Nokogiri::HTML(response.body).css('table tbody tr').select do |row|
          row.css('td').size == Reports::EmployeeDetailedQuery::COLUMN_LABELS.size
        end

        rows.map { |row| row.css('td').first.text.strip }
      end

      before do
        create(:department_employee, employee: engineer, department: filter_department,
                                     position: engineer_position)
        create(:department_employee, employee: manager, department: filter_department,
                                     position: manager_position)
        create(:salary, employee: engineer, department: filter_department)
        create(:salary, employee: manager, department: filter_department)
      end

      it 'filters the detailed report rows by position' do
        get detailed_reports_path(position: engineer_position.id)

        expect(position_filter_report_ids).to include(engineer.id_code.to_s)
        expect(position_filter_report_ids).not_to include(manager.id_code.to_s)
      end

      it 'renders a position selector with the available positions' do
        get detailed_reports_path

        selector = Nokogiri::HTML(response.body).at_css('select[name="position"]')

        expect(selector).to be_present
        expect(selector.text).to include('Інженер', 'Менеджер')
      end

      it 'keeps the position filter in the CSV export form' do
        get detailed_reports_path(position: engineer_position.id)

        form = Nokogiri::HTML(response.body).at_css('form[action*="/reports/detailed.csv"]')

        expect(form.at_css('input[name="position"]')['value']).to eq(engineer_position.id.to_s)
      end

      it 'filters the CSV export by position' do
        get detailed_reports_path(format: :csv), params: { position: engineer_position.id }

        ids = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')[1..].map(&:first)

        expect(ids).to include(engineer.id_code.to_s)
        expect(ids).not_to include(manager.id_code.to_s)
      end

      it 'scopes the position filter to the selected department' do
        other_department = create(:department, name: 'Інший відділ')
        create(:department_employee, employee: engineer, department: other_department)

        get detailed_reports_path(department: other_department.id, position: engineer_position.id)

        expect(position_filter_report_ids).not_to include(engineer.id_code.to_s)
      end

      it 'does not duplicate an employee with several positions' do
        create(:department_employee, employee: engineer, department: filter_department,
                                     position: manager_position)

        get detailed_reports_path(position: engineer_position.id)

        expect(position_filter_report_ids.count(engineer.id_code.to_s)).to eq(1)
      end
    end

    it 'renders one header cell per data column so every column has a label' do
      get detailed_reports_path

      doc = Nokogiri::HTML(response.body)
      header_cells = doc.css('table thead tr').first.css('th').size
      first_data_cells = doc.css('table tbody tr').first.css('td').size

      expect(header_cells).to eq(first_data_cells)
    end

    it 'renders the page number column immediately after the book code' do
      get detailed_reports_path

      headers = Nokogiri::HTML(response.body).css('table thead tr').first.css('th').map { |th| th.text.strip }

      expect(headers[1]).to eq(I18n.t('reports.detailed_columns.book_code'))
      expect(headers[2]).to eq(I18n.t('reports.detailed_columns.page_number'))
    end

    it 'labels the gross salary+vacation and places the tax benefit last' do
      get detailed_reports_path

      doc = Nokogiri::HTML(response.body)
      headers = doc.css('table thead tr').first.css('th').map { |th| th.text.strip }

      expect(headers).to include(I18n.t('reports.detailed_columns.gross_vacation'))
      expect(headers[-2]).to eq(I18n.t('reports.detailed_columns.net_pay'))
      expect(headers.last).to eq(I18n.t('reports.detailed_columns.tax_benefit'))
    end

    it 'renders the header cells with the exact labels, order and alignment classes' do
      get detailed_reports_path

      doc = Nokogiri::HTML(response.body)
      header_cells = doc.css('table thead tr').first.css('th')

      Reports::EmployeeDetailedQuery::COLUMN_LABELS.each_with_index do |(key, _label), index|
        alignment = Reports::EmployeeDetailedQuery::TEXT_COLUMNS.include?(key) ? 'text-left' : 'text-right'

        expect(header_cells[index].text.strip).to eq(I18n.t("reports.detailed_columns.#{key}"))
        expect(header_cells[index]['class']).to include(alignment)
      end
    end

    it 'renders a single empty-state cell spanning all columns' do
      get detailed_reports_path, params: { brigade: 999_999 }

      doc = Nokogiri::HTML(response.body)
      cells = doc.css('table tbody tr').first.css('td')

      expect(cells.size).to eq(1)
      expect(cells.first['colspan']).to eq(Reports::EmployeeDetailedQuery::COLUMN_LABELS.size.to_s)
    end

    describe 'sorting' do
      let!(:top_earner) do
        create(:employee, id_code: '9999999999', first_name: 'Найвищий', last_name: 'Оклад')
      end
      let!(:top_earner_salary) { create(:salary, employee: top_earner, amount_cents: 900_000) }

      def header_links
        Nokogiri::HTML(response.body).css('table thead th a')
      end

      def report_id_codes
        rows = Nokogiri::HTML(response.body).css('table tbody tr').select do |row|
          row.css('td').size == Reports::EmployeeDetailedQuery::COLUMN_LABELS.size
        end

        rows.map { |row| row.css('td').first.text.strip }
      end

      def query_params_for(link)
        Rack::Utils.parse_nested_query(URI.parse(link['href']).query)
      end

      it 'sorts rows by last name ascending by default' do
        brigade = create(:territory_sign, name: 'Бригада Сортування за замовчуванням')
        create(:employee, id_code: '1111111111', first_name: 'Anna', last_name: 'Zulu',
                          territory_sign: brigade)
        create(:employee, id_code: '2222222222', first_name: 'Bohdan', last_name: 'Alpha',
                          territory_sign: brigade)

        get detailed_reports_path(brigade: brigade.id)

        expect(report_id_codes).to eq(%w[2222222222 1111111111])
      end

      it 'renders a Ransack sort link in every header cell' do
        get detailed_reports_path

        expect(header_links.size).to eq(Reports::EmployeeDetailedQuery::COLUMN_LABELS.size)
        expect(query_params_for(header_links.first).dig('q', 's')).to eq('id_code asc')
      end

      it 'sorts rows descending by the requested numeric column' do
        get detailed_reports_path, params: { q: { s: 'base_salary desc' } }

        expect(report_id_codes.first).to eq('9999999999')
      end

      it 'sorts rows ascending by the requested numeric column' do
        get detailed_reports_path, params: { q: { s: 'base_salary asc' } }

        expect(report_id_codes.last).to eq('9999999999')
      end

      it 'sorts rows by page number' do
        brigade = create(:territory_sign, name: 'Бригада Номер')
        create(:employee, id_code: '1111111111', last_name: 'Alpha',
                          page_number: '2-Б111', territory_sign: brigade)
        create(:employee, id_code: '2222222222', last_name: 'Beta',
                          page_number: '1-О11', territory_sign: brigade)

        get detailed_reports_path(brigade: brigade.id, q: { s: 'page_number asc' })

        expect(report_id_codes).to eq(%w[2222222222 1111111111])
      end

      it 'keeps the active filters in the sort links' do
        brigade = create(:territory_sign, name: 'Бригада Сортування')

        get detailed_reports_path(brigade: brigade.id)

        expect(header_links.first['href']).to include("brigade=#{brigade.id}")
      end

      it 'drops the commit and page params from the sort links' do
        get detailed_reports_path(commit: I18n.t('reports.detailed.filter'), page: 2)

        href = header_links.first['href']

        expect(href).not_to include('commit')
        expect(href).not_to include('page=')
      end

      it 'preserves the active sort in the filter form' do
        get detailed_reports_path(q: { s: 'base_salary desc' })

        hidden = Nokogiri::HTML(response.body).at_css('form input[type="hidden"][name="q[s]"]')

        expect(hidden['value']).to eq('base_salary desc')
      end

      it 'falls back to the default order for an unknown sort column' do
        get detailed_reports_path
        default_ids = report_id_codes

        get detailed_reports_path, params: { q: { s: 'not_a_column desc' } }

        expect(response).to have_http_status(:ok)
        expect(report_id_codes).to eq(default_ids)
      end
    end

    context 'with a fully populated employee' do
      include_context 'with a fully populated employee'

      it 'renders the employee cells in the expected column order' do
        cells = rows.first.css('td').map do |cell|
          cell.at_css('select') ? cell.at_css('span').text.strip : cell.text.strip
        end

        expect(cells).to eq(FULLY_POPULATED_ROW)
      end

      it 'renders an inline page number selector using the employee book code' do
        select = Nokogiri::HTML(response.body)
                         .at_css("turbo-frame#employee_page_number_#{employee.id} select")

        expect(select).to be_present
        expect(select['name']).to eq('employee_page_number[number]')
        expect(select['onchange']).to include('requestSubmit')
        expect(select.at_css('option[selected]')['value']).to eq('1')
        expect(select.css('option').map { |option| option['value'] }).to include('1', '2', '100')
        expect(select.parent.text).to include('1-Б99')
      end

      it 'renders a blank selector when the employee has no page number yet' do
        employee.update!(page_number: nil)

        get detailed_reports_path

        select = Nokogiri::HTML(response.body)
                         .at_css("turbo-frame#employee_page_number_#{employee.id} select")

        expect(select).to be_present
        expect(select.at_css('option[selected]')).to be_nil
        expect(select.parent.text).to include('—')
      end

      it 'updates the page number by combining the selected number with the book code' do
        patch reports_page_number_path,
              params: { employee_page_number: { employee_id: employee.id, number: '2' } },
              headers: { 'Accept' => 'text/vnd.turbo-stream.html' }

        expect(response.media_type).to eq('text/vnd.turbo-stream.html')
        expect(response.body).to include("employee_page_number_#{employee.id}")
        expect(response.body).to include('2-Б99')
        expect(employee.reload.page_number).to eq('2-Б99')
      end

      it 'rejects an invalid page number without changing the employee' do
        patch reports_page_number_path,
              params: { employee_page_number: { employee_id: employee.id, number: '0' } },
              headers: { 'Accept' => 'text/vnd.turbo-stream.html' }

        expect(response).to have_http_status(:unprocessable_content)
        expect(employee.reload.page_number).to eq('1-Б99')
      end

      it 'does not render a selector when the employee has no book code' do
        employee.update!(account_book: nil)

        get detailed_reports_path

        frame = Nokogiri::HTML(response.body)
                        .at_css("turbo-frame#employee_page_number_#{employee.id}")

        expect(frame).to be_present
        expect(frame.at_css('select')).to be_nil
        expect(frame.text.strip).to eq('—')
      end

      it 'aligns numeric cells right and emphasises full_name and net_pay' do
        cells = rows.first.css('td')

        expect(cells[5]['class']).to include('font-medium')
        expect(cells[5]['class']).not_to include('text-right')
        expect(cells[6..22].pluck('class')).to all(include('text-right'))
        expect(cells[22]['class']).to include('text-right', 'font-semibold')
        expect(cells[23]['class']).not_to include('text-right')
      end

      it 'renders the tax benefit code as the last cell' do
        child_employee = create(:employee, id_code: '5555555555', children_count: 2)
        create(:salary, employee: child_employee, amount_cents: 200_000)

        get detailed_reports_path

        row = Nokogiri::HTML(response.body).css('table tbody tr').find do |tr|
          tr.css('td').first&.text&.strip == '5555555555'
        end

        expect(row.css('td').last.text.strip).to eq('04')
      end

      it 'renders the totals row with a spanning label, numeric totals and a blank benefit cell' do
        cells = rows.last.css('td')

        expect(cells.size).to eq(19)
        expect(cells.first['colspan']).to eq('6')
        expect(cells.first.text.strip).to eq(I18n.t('reports.detailed.total'))
        expect(cells[1..17].map { |td| td.text.strip }).to eq(FULLY_POPULATED_ROW[6..22])
        expect(cells.last.text.strip).to eq('')
      end
    end

    describe 'CSV export form' do
      let(:brigade) { create(:territory_sign, name: 'Бригада Експорт') }

      it 'renders a separate period selector and a green export button' do
        get detailed_reports_path

        form = Nokogiri::HTML(response.body).at_css('form[action*="/reports/detailed.csv"]')
        period_input = form&.at_css('input[name="period"][type="month"]')
        submit = form&.at_css('input[type="submit"]')

        expect(form).to be_present
        expect(form['data-turbo']).to eq('false')
        expect(period_input).to be_present
        expect(submit['value']).to eq(I18n.t('reports.detailed.export_csv'))
        expect(submit['class']).to include('bg-green-600', 'hover:bg-green-700', 'text-white',
                                           'text-sm', 'font-bold', 'py-2', 'px-4', 'rounded')
      end

      it 'keeps the current filters as hidden fields in the export form' do
        get detailed_reports_path, params: { brigade: brigade.id }

        form = Nokogiri::HTML(response.body).at_css('form[action*="/reports/detailed.csv"]')

        expect(form.at_css('input[name="brigade"]')['value']).to eq(brigade.id.to_s)
        expect(form.at_css('input[type="hidden"][name="commit"]')).to be_nil
        expect(form.at_css('input[type="hidden"][name="controller"]')).to be_nil
        expect(form.at_css('input[type="hidden"][name="action"]')).to be_nil
      end
    end

    context 'when requesting CSV' do
      let(:brigade_one) { create(:territory_sign, name: 'Бригада Один') }
      let(:brigade_two) { create(:territory_sign, name: 'Бригада Два') }
      let(:employee_one) do
        create(:employee, id_code: '1111111111', first_name: 'Перший', last_name: 'Працівник',
                          territory_sign: brigade_one, children_count: 2)
      end
      let(:employee_two) do
        create(:employee, id_code: '2222222222', first_name: 'Другий', last_name: 'Працівник',
                          territory_sign: brigade_two)
      end

      let(:csv_rows) { CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';') }
      let(:csv_id_codes) { csv_rows[1..].map(&:first) }

      before do
        create(:salary, employee: employee_one)
        create(:salary, employee: employee_two)
      end

      it 'returns a CSV attachment response with the detailed filename' do
        get detailed_reports_path(format: :csv)

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq('text/csv')
        expect(response.headers['Content-Disposition']).to include('attachment')
        expect(response.headers['Content-Disposition']).to include("detailed-#{Date.current}.csv")
      end

      it 'names the export file after the selected period' do
        get detailed_reports_path(format: :csv), params: { period: '2025-05' }

        expect(response.headers['Content-Disposition']).to include('detailed-2025-05.csv')
      end

      it 'filters the CSV rows by the selected period' do
        employee_one.salaries.first.update!(amount_cents: 100_000,
                                            period: Date.new(2025, 5, 1),
                                            paid_on: Date.new(2025, 5, 1))

        get detailed_reports_path(format: :csv), params: { period: '2025-05' }

        rows = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')[1..]
        row = rows.find { |csv_row| csv_row.first == '1111111111' }

        expect(row).to be_present
        expect(row[6]).to eq('1000,00')
      end

      it 'renders a parseable CSV document headed by the ID code column' do
        get detailed_reports_path(format: :csv)

        expect(csv_rows).to be_an(Array)
        expect(csv_rows.first.first).to eq(I18n.t('reports.detailed_columns.id_code'))
      end

      it 'appends the stored tax benefit as the last column' do
        get detailed_reports_path(format: :csv)

        expect(csv_rows.first.last).to eq(I18n.t('reports.detailed_columns.tax_benefit'))

        row = csv_rows.find { |csv_row| csv_row.first == employee_one.id_code }
        expect(row.last).to eq('04')
      end

      it 'includes both employees from different brigades' do
        get detailed_reports_path(format: :csv)

        expect(csv_id_codes).to include('1111111111', '2222222222')
      end

      it 'filters the CSV rows by the brigade parameter' do
        get detailed_reports_path(format: :csv), params: { brigade: brigade_one.id }

        expect(csv_id_codes).to include('1111111111')
        expect(csv_id_codes).not_to include('2222222222')
      end

      it 'keeps the html behavior untouched when no format is given' do
        get detailed_reports_path

        expect(response.media_type).to eq('text/html')
      end
    end
  end

  describe 'GET /reports/detailed pagination' do
    let!(:salary) { nil } # disable the shared salary/employee so the employee count is deterministic
    let(:brigade) { create(:territory_sign, name: 'Бригада Пагінація') }
    let(:department) { create(:department, name: 'Відділ Пагінація') }
    let!(:employees) { create_list(:employee, 25, territory_sign: brigade) }

    def parsed_doc
      Nokogiri::HTML(response.body)
    end

    def employee_rows
      parsed_doc.css('table tbody tr').select do |row|
        row.css('td').size == Reports::EmployeeDetailedQuery::COLUMN_LABELS.size
      end
    end

    def employee_id_codes
      employee_rows.map { |row| row.css('td').first.text.strip }
    end

    def totals_row
      parsed_doc.css('table tbody tr').find do |row|
        row.css('td').size < Reports::EmployeeDetailedQuery::COLUMN_LABELS.size
      end
    end

    it 'shows 20 employees per page' do
      get detailed_reports_path

      expect(employee_rows.size).to eq(20)
    end

    it 'shows the remaining employees on the second page' do
      get detailed_reports_path(page: 2)

      expect(employee_rows.size).to eq(5)
    end

    it 'does not repeat employees across pages' do
      get detailed_reports_path
      first_page_ids = employee_id_codes

      get detailed_reports_path(page: 2)
      second_page_ids = employee_id_codes

      expect(first_page_ids & second_page_ids).to be_empty
      expect((first_page_ids + second_page_ids).sort).to eq(employees.map { |e| e.id_code.to_s }.sort)
    end

    it 'keeps the totals row for all filtered employees, not just the current page' do
      employees.each do |employee|
        create(:salary, employee: employee, department: department, amount_cents: 100_000)
      end

      get detailed_reports_path

      expect(totals_row.text).to include('25000,00')
    end

    it 'renders the pagination navigation inside the report turbo frame' do
      get detailed_reports_path

      frame = parsed_doc.at_css('turbo-frame#detailed_report_table')

      expect(frame).to be_present
      expect(frame.at_css('nav.pagy')).to be_present
      expect(frame.at_css('a[href*="page=2"]')).to be_present
    end

    it 'renders the pagination navigation above the table' do
      get detailed_reports_path

      frame = parsed_doc.at_css('turbo-frame#detailed_report_table')
      top_pagination = frame.at_css('#detailed_report_pagination_top')

      expect(top_pagination).to be_present
      expect(top_pagination.at_css('nav.pagy')).to be_present
      expect(frame.to_html.index(top_pagination.to_html)).to be < frame.to_html.index('<table')
    end

    it 'keeps the active filters in the pagination links' do
      get detailed_reports_path(brigade: brigade.id)

      link = parsed_doc.at_css('a[href*="page=2"]')

      expect(link['href']).to include("brigade=#{brigade.id}")
    end

    it 'keeps the position filter in the pagination links' do
      position = create(:position, department: department)
      employees.each do |employee|
        create(:department_employee, employee: employee, department: department, position: position)
      end

      get detailed_reports_path(position: position.id)

      link = parsed_doc.at_css('a[href*="page=2"]')

      expect(link['href']).to include("position=#{position.id}")
    end

    it 'keeps the active sort in the pagination links' do
      get detailed_reports_path(q: { s: 'base_salary desc' })

      link = parsed_doc.at_css('a[href*="page=2"]')
      query = Rack::Utils.parse_nested_query(URI.parse(link['href']).query)

      expect(query.dig('q', 's')).to eq('base_salary desc')
    end

    it 'sorts all employees before paginating' do
      employees.each_with_index do |employee, index|
        create(:salary, employee: employee, department: department, amount_cents: (index + 1) * 10_000)
      end

      get detailed_reports_path(q: { s: 'base_salary desc' })

      expect(employee_id_codes).to eq(employees.last(20).reverse.map { |e| e.id_code.to_s })

      get detailed_reports_path(q: { s: 'base_salary desc' }, page: 2)

      expect(employee_id_codes).to eq(employees.first(5).reverse.map { |e| e.id_code.to_s })
    end

    it 'drops the commit param from the pagination links' do
      get detailed_reports_path(commit: I18n.t('reports.detailed.filter'))

      link = parsed_doc.at_css('a[href*="page=2"]')

      expect(link['href']).not_to include('commit')
    end

    it 'keeps all employees in the CSV export regardless of the page param' do
      get detailed_reports_path(format: :csv, page: 2)

      csv = CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')
      ids = csv[1..].reject { |row| row.first == I18n.t('reports.detailed.total') }.map(&:first)

      expect(ids).to match_array(employees.map { |e| e.id_code.to_s })
    end

    it 'does not pass the page param to the CSV export form' do
      get detailed_reports_path(page: 2)

      form = parsed_doc.at_css('form[action*="/reports/detailed.csv"]')

      expect(form.at_css('input[name="page"]')).to be_nil
    end

    it 'handles out-of-range pages without raising' do
      get detailed_reports_path(page: 999)

      expect(response).to have_http_status(:ok)
    end
  end

  describe 'GET /reports/earnings' do
    let!(:salary) { nil } # disable the shared salary so the rows are deterministic
    let(:farm) { create(:department, name: 'Ферма') }
    let(:autopark) { create(:department, name: 'Автопарк') }
    let(:milkmaid) { create(:position, department: farm, position_name: 'доярка') }
    let(:mechanic) { create(:position, department: farm, position_name: 'механік') }
    let(:driver) { create(:position, department: autopark, position_name: 'водій') }
    let(:petrenko) do
      create(:employee, id_code: '1234567890', last_name: 'Петренко',
                        first_name: 'Іван', patronic_name: 'Іванович')
    end
    let(:ivanenko) do
      create(:employee, id_code: '0987654321', last_name: 'Іваненко',
                        first_name: 'Марія', patronic_name: 'Петрівна')
    end
    let(:report_period) { Date.new(2025, 5, 1) }

    def create_period_salary(employee, department, position, amount_cents)
      create(:department_employee, employee: employee, department: department, position: position) if position
      create(:salary, employee: employee, department: department, position: position,
                      amount_cents: amount_cents, period: report_period, paid_on: report_period)
    end

    before do
      create_period_salary(petrenko, farm, milkmaid, 100_000)
      create_period_salary(petrenko, farm, mechanic, 50_000)
      create_period_salary(ivanenko, autopark, driver, 25_000)
    end

    def earnings_headers
      Nokogiri::HTML(response.body).css('table thead th').map { |th| th.text.squish }
    end

    def earnings_rows(id_code)
      Nokogiri::HTML(response.body).css('table tbody tr').select do |row|
        row.css('td').first&.text&.strip == id_code
      end
    end

    def earnings_row_cells(id_code)
      earnings_rows(id_code).first.css('td').map { |cell| cell.text.squish }
    end

    it 'returns a successful response' do
      get earnings_reports_path(period: '2025-05')

      expect(response).to have_http_status(:ok)
    end

    it 'links each employee ID code to their profile page as a black numeric link' do
      get earnings_reports_path(period: '2025-05')

      link = Nokogiri::HTML(response.body).at_css("a[href='#{employee_path(petrenko)}']")

      expect(link).to be_present
      expect(link.text.strip).to eq(petrenko.id_code)
      expect(link['class'].split).to include('number-link')
      expect(link['class'].split).not_to include('text-blue-600')
    end

    it 'renders numeric report cells one size larger than the surrounding text' do
      get earnings_reports_path(period: '2025-05')

      total_cell = Nokogiri::HTML(response.body)
                           .css('table tbody tr td')
                           .find { |cell| cell.text.strip == '1500,00' }

      expect(total_cell['class'].split).to include('text-base')
    end

    it 'renders the fixed headers followed by dynamic department columns' do
      get earnings_reports_path(period: '2025-05')

      expect(earnings_headers).to eq(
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
      get earnings_reports_path(period: '2025-05')

      expect(earnings_row_cells('1234567890')).to eq(
        ['1234567890', 'Петренко Іван Іванович', '1500,00', '0,00', '1500,00']
      )
      expect(earnings_row_cells('0987654321')).to eq(
        ['0987654321', 'Іваненко Марія Петрівна', '250,00', '250,00', '0,00']
      )
    end

    it 'combines several positions of the same department into one column' do
      get earnings_reports_path(period: '2025-05')

      expect(earnings_headers.count('Ферма')).to eq(1)
      expect(earnings_headers).not_to include('Ферма доярка', 'Ферма механік')
      expect(earnings_row_cells('1234567890')).to eq(
        ['1234567890', 'Петренко Іван Іванович', '1500,00', '0,00', '1500,00']
      )
    end

    it 'adds a department column for salaries without a position' do
      employee = create(:employee, id_code: '1111111111', last_name: 'Без', first_name: 'Посади')
      create(:salary, employee: employee, department: farm, amount_cents: 40_000,
                      period: report_period, paid_on: report_period)

      get earnings_reports_path(period: '2025-05')

      headers = earnings_headers
      department_index = headers.index('Ферма')
      cells = earnings_row_cells('1111111111')

      expect(department_index).to be_present
      expect(cells[2]).to eq('400,00')
      expect(cells[department_index]).to eq('400,00')
    end

    it 'defaults the period filter to the current working month' do
      user.update!(current_working_month: report_period)

      get earnings_reports_path

      input = Nokogiri::HTML(response.body).at_css('input[name="period"][type="month"]')

      expect(input['value']).to eq('2025-05')
      expect(earnings_rows('1234567890')).to be_present
    end

    it 'links to the CSV export with the selected period' do
      get earnings_reports_path(period: '2025-05')

      link = Nokogiri::HTML(response.body).at_css('a[href*="/reports/earnings.csv"]')

      expect(link).to be_present
      expect(link.text.strip).to eq(I18n.t('reports.earnings.export_csv'))
      expect(link['href']).to include('period=2025-05')
      expect(link['data-turbo']).to eq('false')
    end

    describe 'filters' do
      def earnings_form
        Nokogiri::HTML(response.body).at_css('form[action="/reports/earnings"]')
      end

      it 'renders the shared report filter controls' do
        get earnings_reports_path(period: '2025-05')

        form = earnings_form

        expect(form.at_css('input[name="date_from"][type="date"]')).to be_present
        expect(form.at_css('input[name="date_to"][type="date"]')).to be_present
        expect(form.at_css('input[name="period"][type="month"]')).to be_present
        expect(form.at_css('select[name="department"]')).to be_present
        expect(form.at_css('select[name="position"]')).to be_present
        expect(form.at_css('select[name="brigade"]')).to be_present
        expect(form.at_css('select[name="account_book"]')).to be_present
        expect(form.at_css('select[name="benefit"]')).to be_present
        expect(form.at_css('input[name="employee_search"]')).to be_present
      end

      it 'filters rows and columns by department' do
        get earnings_reports_path(period: '2025-05', department: farm.id)

        expect(earnings_rows('1234567890')).to be_present
        expect(earnings_rows('0987654321')).to be_empty
        expect(earnings_headers).to eq(
          [
            I18n.t('reports.earnings.id_code'),
            I18n.t('reports.earnings.full_name'),
            I18n.t('reports.earnings.total_salary'),
            'Ферма'
          ]
        )
      end

      it 'filters rows by position' do
        get earnings_reports_path(period: '2025-05', position: milkmaid.id)

        expect(earnings_row_cells('1234567890')).to eq(
          ['1234567890', 'Петренко Іван Іванович', '1000,00', '1000,00']
        )
        expect(earnings_rows('0987654321')).to be_empty
      end

      it 'filters rows by brigade' do
        petrenko.update!(territory_sign: create(:territory_sign, name: 'Бригада 1'))

        get earnings_reports_path(period: '2025-05', brigade: petrenko.territory_sign_id)

        expect(earnings_rows('1234567890')).to be_present
        expect(earnings_rows('0987654321')).to be_empty
      end

      it 'filters rows by account book' do
        create(:account_book, employee: petrenko, code: 'Б55')

        get earnings_reports_path(period: '2025-05', account_book: 'Б55')

        expect(earnings_rows('1234567890')).to be_present
        expect(earnings_rows('0987654321')).to be_empty
      end

      it 'filters rows by employee search' do
        get earnings_reports_path(period: '2025-05', employee_search: 'Іваненко')

        expect(earnings_rows('1234567890')).to be_empty
        expect(earnings_rows('0987654321')).to be_present
      end

      it 'filters rows by the applied tax benefit code' do
        child = create(:employee, id_code: '5555555555', last_name: 'Дитина',
                                  first_name: 'Іван', children_count: 2)
        create_period_salary(child, farm, milkmaid, 200_000)

        get earnings_reports_path(period: '2025-05', benefit: '04')

        expect(earnings_rows('5555555555')).to be_present
        expect(earnings_rows('1234567890')).to be_empty
        expect(earnings_rows('0987654321')).to be_empty
      end

      it 'filters employees without an applied benefit' do
        high_income = create(:employee, id_code: '6666666666', last_name: 'Безпільговий',
                                        first_name: 'Петро')
        create_period_salary(high_income, farm, mechanic, 500_000)

        get earnings_reports_path(period: '2025-05', benefit: 'none')

        expect(earnings_rows('6666666666')).to be_present
        expect(earnings_rows('1234567890')).to be_empty
        expect(earnings_rows('0987654321')).to be_empty
      end

      it 'uses a date range instead of the month filter' do
        get earnings_reports_path(date_from: '2025-05-01', date_to: '2025-05-31')

        month_input = earnings_form.at_css('input[name="period"]')

        expect(month_input['value']).to be_blank
        expect(earnings_rows('1234567890')).to be_present
      end

      it 'keeps the active filters in the CSV export link' do
        get earnings_reports_path(period: '2025-05', department: farm.id,
                                  employee_search: 'Петренко', benefit: '01')

        link = Nokogiri::HTML(response.body).at_css('a[href*="/reports/earnings.csv"]')

        expect(link['href']).to include('period=2025-05')
        expect(link['href']).to include("department=#{farm.id}")
        expect(link['href']).to include('employee_search=')
        expect(link['href']).to include('benefit=01')
      end

      it 'keeps a date range in the CSV export link without a month period' do
        get earnings_reports_path(date_from: '2025-05-01', date_to: '2025-05-31')

        link = Nokogiri::HTML(response.body).at_css('a[href*="/reports/earnings.csv"]')

        expect(link['href']).to include('date_from=2025-05-01')
        expect(link['href']).to include('date_to=2025-05-31')
        expect(link['href']).not_to include('period=')
      end
    end

    context 'when requesting CSV' do
      def parsed_csv
        CSV.parse(response.body.delete_prefix("\uFEFF"), col_sep: ';')
      end

      it 'returns a CSV attachment named after the report period' do
        get earnings_reports_path(format: :csv), params: { period: '2025-05' }

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq('text/csv')
        expect(response.headers['Content-Disposition']).to include('attachment')
        expect(response.headers['Content-Disposition']).to include('earnings-2025-05.csv')
      end

      it 'renders the fixed headers followed by dynamic department columns' do
        get earnings_reports_path(format: :csv), params: { period: '2025-05' }

        expect(parsed_csv.first).to eq(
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
        get earnings_reports_path(format: :csv), params: { period: '2025-05' }

        expect(parsed_csv.find { |row| row.first == '1234567890' })
          .to eq(['1234567890', 'Петренко Іван Іванович', '1500,00', '0,00', '1500,00'])
        expect(parsed_csv.find { |row| row.first == '0987654321' })
          .to eq(['0987654321', 'Іваненко Марія Петрівна', '250,00', '250,00', '0,00'])
      end

      it 'renders a grand totals row' do
        get earnings_reports_path(format: :csv), params: { period: '2025-05' }

        expect(parsed_csv.last).to eq(
          [I18n.t('reports.earnings.total'), '', '1750,00', '', '']
        )
      end

      it 'applies the report filters to the exported rows and columns' do
        get earnings_reports_path(format: :csv), params: { period: '2025-05', department: farm.id }

        expect(parsed_csv.first).to eq(
          [
            I18n.t('reports.earnings.id_code'),
            I18n.t('reports.earnings.full_name'),
            I18n.t('reports.earnings.total_salary'),
            'Ферма'
          ]
        )
        expect(parsed_csv.map(&:first)).to include('1234567890')
        expect(parsed_csv.map(&:first)).not_to include('0987654321')
      end

      it 'exports the selected date range instead of the month period' do
        get earnings_reports_path(format: :csv),
            params: { date_from: '2025-05-01', date_to: '2025-05-31' }

        expect(parsed_csv.map(&:first)).to include('1234567890', '0987654321')
      end

      it 'exports only employees matching the benefit filter' do
        child = create(:employee, id_code: '5555555555', last_name: 'Дитина',
                                  first_name: 'Іван', children_count: 2)
        create_period_salary(child, farm, milkmaid, 200_000)

        get earnings_reports_path(format: :csv), params: { period: '2025-05', benefit: '04' }

        expect(parsed_csv.map(&:first)).to include('5555555555')
        expect(parsed_csv.map(&:first)).not_to include('1234567890', '0987654321')
      end
    end
  end

  describe 'CSV export without authentication' do
    before { sign_out user }

    it 'does not return the summary data' do
      get summary_reports_path(format: :csv)

      expect(response).to have_http_status(:unauthorized)
      expect(response.headers['Content-Disposition']).to be_nil
    end

    it 'does not return the detailed data' do
      get detailed_reports_path(format: :csv)

      expect(response).to have_http_status(:unauthorized)
      expect(response.headers['Content-Disposition']).to be_nil
    end

    it 'does not return the earnings data' do
      get earnings_reports_path(format: :csv)

      expect(response).to have_http_status(:unauthorized)
      expect(response.headers['Content-Disposition']).to be_nil
    end
  end
end
