module MysqlDiagnostics
  class DiagnosticConnection < SimpleDelegator
    def current_database = "syrus_production"
    def adapter_name = "Mysql2"
  end

  def mysql_connection
    ActiveRecord::Base.connection
  end

  # Keep Rails on its test database and simulate only MySQL diagnostics.
  def stub_mysql(processes: [])
    connection = DiagnosticConnection.new(mysql_connection)
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)
    allow(mysql_connection).to receive(:exec_query).and_call_original
    allow(mysql_connection).to receive(:exec_query).with(/\A(?:SHOW |SELECT .*?(?:information|performance)_schema\.)/i).and_return([])
    allow(mysql_connection).to receive(:exec_query).with("SHOW FULL PROCESSLIST") { processes.dup }
    allow(mysql_connection).to receive(:exec_query).with(/SHOW GLOBAL STATUS/).and_return([
      { "Variable_name" => "Threads_connected", "Value" => processes.length.to_s },
      { "Variable_name" => "Threads_running", "Value" => processes.length.to_s }
    ])
    allow(mysql_connection).to receive(:execute).and_call_original
    allow(mysql_connection).to receive(:execute).with(/\AKILL /i).and_return(true)
  end

  def expect_no_mysql_access
    expect(mysql_connection).not_to have_received(:exec_query).with(/\A(?:SHOW |SELECT .*?_schema\.)/i)
    expect(mysql_connection).not_to have_received(:execute).with(/\AKILL /i)
  end

  def status_processes
    (1..6).map { |id| { "Id" => id, "Command" => "Query", "Time" => id, "Info" => "SELECT #{id}" } }
  end
end
