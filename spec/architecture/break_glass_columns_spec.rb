require "rails_helper"

RSpec.describe "Break-glass column boundary" do
  it "rejects every other Job column, aliases and arbitrary keys before reading or writing" do
    tool = BreakGlass::StateTools::SetColumn
    allowed = %w[branch_name pr_number]
    expect(tool::COLUMNS.keys).to match_array(allowed)
    job = Job.new(id: 1)
    expect(job).not_to receive(:update!)
    (Job.column_names + Job.attribute_aliases.keys + %w[unknown state=] - allowed).each do |column|
      operation = tool.new(Run.new(job:), column:, old_value: nil, new_value: nil)
      expect { operation.execute(job.id) }.to raise_error(BreakGlass::StateTools::Refused) do |error|
        expect(error.code).to eq(:unknown_column)
      end
    end
  end
end
