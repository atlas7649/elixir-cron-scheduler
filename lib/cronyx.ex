defmodule Cronyx do
  @moduledoc """
  Cronyx parses five-field cron expressions and computes upcoming run times.

  It supports `NaiveDateTime` and `DateTime` values and preserves their
  calendar and (for `DateTime`) offset information in computed results.
  """

  defstruct [
    :minute,
    :hour,
    :day,
    :month,
    :weekday,
    :dom_restricted,
    :dow_restricted
  ]

  @type t :: %__MODULE__{
          minute: MapSet.t(integer()),
          hour: MapSet.t(integer()),
          day: MapSet.t(integer()),
          month: MapSet.t(integer()),
          weekday: MapSet.t(integer()),
          dom_restricted: boolean(),
          dow_restricted: boolean()
        }

  @doc "Parses a cron expression into a reusable cron struct."
  def parse(expression) when is_binary(expression) do
    trimmed = String.trim(expression)

    if trimmed == "" do
      {:error, :invalid_field_count}
    else
      fields = String.split(trimmed)

      if length(fields) != 5 do
        {:error, :invalid_field_count}
      else
        [minute, hour, day, month, weekday] = fields

        with {:ok, minute_set, _minute_restricted} <- parse_field(minute, 0, 59),
             {:ok, hour_set, _hour_restricted} <- parse_field(hour, 0, 23),
             {:ok, day_set, day_restricted} <- parse_field(day, 1, 31),
             {:ok, month_set, _month_restricted} <-
               parse_field(month, 1, 12, month_names()),
             {:ok, weekday_set, weekday_restricted} <-
               parse_field(weekday, 0, 7, weekday_names()) do
          weekday_set = normalize_weekday_set(weekday_set)

          {:ok,
           %__MODULE__{
             minute: minute_set,
             hour: hour_set,
             day: day_set,
             month: month_set,
             weekday: weekday_set,
             dom_restricted: day_restricted,
             dow_restricted: weekday_restricted
           }}
        end
      end
    end
  end

  def parse(_), do: {:error, :invalid_expression}

  @doc "Reports whether an expression is a valid cron expression."
  def valid?(expression) when is_binary(expression) do
    match?({:ok, _cron}, parse(expression))
  end

  def valid?(_), do: false

  @doc "Reports whether a datetime matches a cron expression."
  def matches?(expression, datetime) do
    case normalize_expression(expression) do
      {:ok, cron} -> datetime_matches?(cron, datetime)
      _ -> false
    end
  end

  @doc "Computes the next run time after the given datetime."
  def next(expression, datetime) do
    with {:ok, cron} <- normalize_expression(expression),
         {:ok, result} <- find_next(cron, datetime) do
      {:ok, result}
    else
      {:error, _reason} = error -> error
    end
  end

  @doc "Computes the next run time from the current UTC time."
  def next_from_now(expression) do
    now = DateTime.utc_now()
    next(expression, %DateTime{now | microsecond: {0, 0}})
  end

  @doc "Computes the requested number of upcoming run times."
  def next_occurrences(expression, datetime, count) do
    with {:ok, cron} <- normalize_expression(expression),
         {:ok, _count} <- validate_count(count),
         {:ok, valid_datetime} <- validate_datetime(datetime) do
      collect_occurrences(cron, valid_datetime, count, [])
    end
  end

  defp normalize_expression(expression) when is_binary(expression), do: parse(expression)
  defp normalize_expression(%__MODULE__{} = cron), do: {:ok, cron}
  defp normalize_expression(_), do: {:error, :invalid_expression}

  defp validate_count(count) when is_integer(count) and count >= 0 do
    {:ok, count}
  end

  defp validate_count(_), do: {:error, :invalid_count}

  defp validate_datetime(%NaiveDateTime{} = datetime) do
    datetime = canonicalize_naive(datetime)

    if valid_naive_datetime?(datetime) do
      {:ok, datetime}
    else
      {:error, :invalid_datetime}
    end
  end

  defp validate_datetime(%DateTime{} = datetime) do
    datetime = canonicalize_datetime(datetime)

    if valid_datetime?(datetime) do
      {:ok, datetime}
    else
      {:error, :invalid_datetime}
    end
  end

  defp validate_datetime(_), do: {:error, :invalid_datetime}

  defp collect_occurrences(_cron, _current, 0, acc), do: {:ok, Enum.reverse(acc)}

  defp collect_occurrences(cron, current, count, acc) do
    case next(cron, current) do
      {:ok, result} -> collect_occurrences(cron, result, count - 1, [result | acc])
      {:error, reason} -> {:error, reason}
    end
  end

  defp datetime_matches?(cron, %NaiveDateTime{} = datetime) do
    datetime = canonicalize_naive(datetime)

    valid_naive_datetime?(datetime) and
      datetime.second == 0 and
      datetime.microsecond == {0, 0} and
      MapSet.member?(cron.minute, datetime.minute) and
      MapSet.member?(cron.hour, datetime.hour) and
      MapSet.member?(cron.month, datetime.month) and
      day_matches?(cron, datetime.calendar, datetime.year, datetime.month, datetime.day)
  end

  defp datetime_matches?(cron, %DateTime{} = datetime) do
    datetime = canonicalize_datetime(datetime)

    valid_datetime?(datetime) and
      datetime.second == 0 and
      datetime.microsecond == {0, 0} and
      MapSet.member?(cron.minute, datetime.minute) and
      MapSet.member?(cron.hour, datetime.hour) and
      MapSet.member?(cron.month, datetime.month) and
      day_matches?(cron, datetime.calendar, datetime.year, datetime.month, datetime.day)
  end

  defp datetime_matches?(_cron, _datetime), do: false

  defp find_next(%__MODULE__{} = cron, %NaiveDateTime{} = start) do
    start = canonicalize_naive(start)

    if valid_naive_datetime?(start) do
      base = truncate_naive(start)
      limit = add_years_naive(base, 5)
      search_days(cron, start, limit, {base.year, base.month, base.day}, :naive)
    else
      {:error, :invalid_datetime}
    end
  end

  defp find_next(%__MODULE__{} = cron, %DateTime{} = start) do
    start = canonicalize_datetime(start)

    if valid_datetime?(start) do
      base = truncate_datetime(start)
      limit = add_years_datetime(base, 5)
      search_days(cron, start, limit, {base.year, base.month, base.day}, :datetime)
    else
      {:error, :invalid_datetime}
    end
  end

  defp find_next(_cron, _datetime), do: {:error, :invalid_datetime}

  defp search_days(_cron, _start, limit, {year, month, day}, _kind)
       when {year, month, day} > {limit.year, limit.month, limit.day} do
    {:error, :no_occurrence_within_range}
  end

  defp search_days(cron, start, limit, {year, month, day}, kind) do
    calendar = start_calendar(start)

    cond do
      not calendar.valid_date?(year, month, day) ->
        search_days(cron, start, limit, increment_date(calendar, year, month, day), kind)

      not MapSet.member?(cron.month, month) ->
        {next_year, next_month} = next_allowed_month(year, month, cron.month)
        search_days(cron, start, limit, {next_year, next_month, 1}, kind)

      not day_matches?(cron, calendar, year, month, day) ->
        search_days(cron, start, limit, increment_date(calendar, year, month, day), kind)

      true ->
        case find_time(cron, calendar, year, month, day, start, limit, kind) do
          {:ok, result} ->
            {:ok, result}

          :none ->
            search_days(cron, start, limit, increment_date(calendar, year, month, day), kind)
        end
    end
  end

  defp find_time(cron, calendar, year, month, day, start, limit, :naive) do
    find_time_naive(cron, calendar, year, month, day, start, limit)
  end

  defp find_time(cron, calendar, year, month, day, start, limit, :datetime) do
    find_time_datetime(cron, calendar, year, month, day, start, limit)
  end

  defp find_time_naive(cron, calendar, year, month, day, start, limit) do
    hours = cron.hour |> MapSet.to_list() |> Enum.sort()
    minutes = cron.minute |> MapSet.to_list() |> Enum.sort()

    result =
      Enum.find_value(hours, fn hour ->
        Enum.find_value(minutes, fn minute ->
          candidate = %NaiveDateTime{
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: 0,
            microsecond: {0, 0},
            calendar: calendar
          }

          if NaiveDateTime.compare(candidate, start) == :gt and
               NaiveDateTime.compare(candidate, limit) in [:lt, :eq] do
            candidate
          else
            nil
          end
        end)
      end)

    case result do
      nil -> :none
      candidate -> {:ok, candidate}
    end
  end

  defp find_time_datetime(cron, calendar, year, month, day, start, limit) do
    hours = cron.hour |> MapSet.to_list() |> Enum.sort()
    minutes = cron.minute |> MapSet.to_list() |> Enum.sort()

    result =
      Enum.find_value(hours, fn hour ->
        Enum.find_value(minutes, fn minute ->
          wall = %NaiveDateTime{
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: 0,
            microsecond: {0, 0},
            calendar: calendar
          }

          candidate = make_datetime(wall, start)

          if DateTime.compare(candidate, start) == :gt and
               DateTime.compare(candidate, limit) in [:lt, :eq] do
            candidate
          else
            nil
          end
        end)
      end)

    case result do
      nil -> :none
      candidate -> {:ok, candidate}
    end
  end

  defp day_matches?(cron, calendar, year, month, day) do
    if not calendar.valid_date?(year, month, day) do
      false
    else
      dom_match = MapSet.member?(cron.day, day)
      weekday = day_of_week_cron(calendar, year, month, day)
      dow_match = MapSet.member?(cron.weekday, weekday)

      cond do
        cron.dom_restricted and cron.dow_restricted -> dom_match or dow_match
        cron.dom_restricted -> dom_match
        cron.dow_restricted -> dow_match
        true -> true
      end
    end
  end

  defp day_of_week_cron(calendar, year, month, day) do
    date = %Date{year: year, month: month, day: day, calendar: calendar}

    if function_exported?(calendar, :day_of_week, 1) do
      case apply(calendar, :day_of_week, [date]) do
        weekday when is_integer(weekday) ->
          if weekday == 7, do: 0, else: weekday

        _ ->
          fallback_day_of_week(year, month, day)
      end
    else
      fallback_day_of_week(year, month, day)
    end
  end

  defp fallback_day_of_week(year, month, day) do
    rem(:calendar.day_of_the_week({year, month, day}), 7)
  end

  defp start_calendar(%NaiveDateTime{calendar: calendar}), do: calendar
  defp start_calendar(%DateTime{calendar: calendar}), do: calendar

  defp truncate_naive(datetime) do
    %NaiveDateTime{datetime | second: 0, microsecond: {0, 0}}
  end

  defp truncate_datetime(datetime) do
    %DateTime{datetime | second: 0, microsecond: {0, 0}}
  end

  defp canonicalize_naive(%NaiveDateTime{} = naive) do
    %NaiveDateTime{naive | microsecond: canonical_microsecond(naive.microsecond)}
  end

  defp canonicalize_datetime(%DateTime{} = datetime) do
    %DateTime{datetime | microsecond: canonical_microsecond(datetime.microsecond)}
  end

  defp canonical_microsecond({0, precision})
       when is_integer(precision) and precision >= 0 and precision <= 6 do
    {0, 0}
  end

  defp canonical_microsecond({value, precision})
       when is_integer(value) and value >= 0 and value <= 999_999 and
              is_integer(precision) and precision >= 0 and precision <= 6 do
    scale = microsecond_step(precision)
    scaled = value * scale

    if scaled <= 999_999 do
      if scaled == 0 do
        {0, 0}
      else
        tz = trailing_zeros(scaled, 0)
        {div(scaled, microsecond_step(6 - tz)), 6 - tz}
      end
    else
      {value, precision}
    end
  end

  defp canonical_microsecond(microsecond), do: microsecond

  defp trailing_zeros(0, count), do: count

  defp trailing_zeros(value, count) when rem(value, 10) == 0 do
    trailing_zeros(div(value, 10), count + 1)
  end

  defp trailing_zeros(_value, count), do: count

  defp valid_naive_datetime?(%NaiveDateTime{} = datetime) do
    valid_calendar_date?(datetime.calendar, datetime.year, datetime.month, datetime.day) and
      valid_time?(datetime.hour, datetime.minute, datetime.second, datetime.microsecond)
  end

  defp valid_datetime?(%DateTime{} = datetime) do
    valid_calendar_date?(datetime.calendar, datetime.year, datetime.month, datetime.day) and
      valid_time?(datetime.hour, datetime.minute, datetime.second, datetime.microsecond) and
      is_integer(datetime.utc_offset) and
      is_integer(datetime.std_offset) and
      is_binary(datetime.time_zone) and
      datetime.time_zone != "" and
      is_binary(datetime.zone_abbr) and
      datetime.zone_abbr != ""
  end

  defp valid_calendar_date?(calendar, year, month, day) do
    is_atom(calendar) and is_integer(year) and is_integer(month) and is_integer(day) and
      function_exported?(calendar, :valid_date?, 3) and
      calendar.valid_date?(year, month, day)
  end

  defp valid_time?(hour, minute, second, microsecond) do
    is_integer(hour) and is_integer(minute) and is_integer(second) and
      hour in 0..23 and minute in 0..59 and second in 0..59 and
      valid_microsecond?(microsecond)
  end

  defp valid_microsecond?({value, precision})
       when is_integer(value) and value >= 0 and value <= 999_999 and
              is_integer(precision) and precision >= 0 and precision <= 6 do
    scaled = value * microsecond_step(precision)

    scaled <= 999_999 and
      canonical_microsecond({value, precision}) == {value, precision}
  end

  defp valid_microsecond?(_), do: false

  defp microsecond_step(0), do: 1_000_000
  defp microsecond_step(1), do: 100_000
  defp microsecond_step(2), do: 10_000
  defp microsecond_step(3), do: 1_000
  defp microsecond_step(4), do: 100
  defp microsecond_step(5), do: 10
  defp microsecond_step(6), do: 1

  defp add_years_naive(datetime, years) do
    year = datetime.year + years
    day = adjust_day(year, datetime.month, datetime.day, datetime.calendar)

    %NaiveDateTime{
      year: year,
      month: datetime.month,
      day: day,
      hour: datetime.hour,
      minute: datetime.minute,
      second: 0,
      microsecond: {0, 0},
      calendar: datetime.calendar
    }
  end

  defp add_years_datetime(datetime, years) do
    year = datetime.year + years
    day = adjust_day(year, datetime.month, datetime.day, datetime.calendar)

    %DateTime{
      year: year,
      month: datetime.month,
      day: day,
      hour: datetime.hour,
      minute: datetime.minute,
      second: 0,
      microsecond: {0, 0},
      time_zone: datetime.time_zone,
      utc_offset: datetime.utc_offset,
      std_offset: datetime.std_offset,
      zone_abbr: datetime.zone_abbr,
      calendar: datetime.calendar
    }
  end

  defp adjust_day(year, month, day, calendar) do
    if calendar.valid_date?(year, month, day) do
      day
    else
      Enum.reduce_while(day..1, day, fn candidate, _accumulator ->
        if calendar.valid_date?(year, month, candidate) do
          {:halt, candidate}
        else
          {:cont, candidate - 1}
        end
      end)
    end
  end

  defp increment_date(calendar, year, month, day) do
    day = day + 1

    cond do
      day <= days_in_month(calendar, year, month) ->
        {year, month, day}

      month < 12 ->
        {year, month + 1, 1}

      true ->
        {year + 1, 1, 1}
    end
  end

  defp next_allowed_month(year, month, allowed_months) do
    future =
      allowed_months
      |> MapSet.to_list()
      |> Enum.filter(&(&1 > month))
      |> Enum.sort()

    case future do
      [next_month | _rest] ->
        {year, next_month}

      [] ->
        next_month = allowed_months |> MapSet.to_list() |> Enum.min()
        {year + 1, next_month}
    end
  end

  defp days_in_month(calendar, year, month) do
    if function_exported?(calendar, :days_in_month, 2) do
      apply(calendar, :days_in_month, [year, month])
    else
      :calendar.last_day_of_month(year, month)
    end
  end

  defp make_datetime(wall, original) do
    %DateTime{
      year: wall.year,
      month: wall.month,
      day: wall.day,
      hour: wall.hour,
      minute: wall.minute,
      second: 0,
      microsecond: {0, 0},
      time_zone: original.time_zone,
      utc_offset: original.utc_offset,
      std_offset: original.std_offset,
      zone_abbr: original.zone_abbr,
      calendar: original.calendar
    }
  end

  defp parse_field(field, min, max, names \\ %{}) do
    restricted = field not in ["*", "?"]
    parts = String.split(field, ",")

    if Enum.any?(parts, &(&1 == "")) do
      {:error, :empty_field}
    else
      result =
        Enum.reduce_while(parts, MapSet.new(), fn part, accumulator ->
          case parse_part(part, min, max, names) do
            {:ok, values} -> {:cont, MapSet.union(accumulator, values)}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      case result do
        {:error, reason} -> {:error, reason}
        set -> {:ok, set, restricted}
      end
    end
  end

  defp parse_part(part, min, max, names) do
    case String.split(part, "/") do
      [base] ->
        with {:ok, range} <- build_range(base, min, max, names, 1) do
          values = for value <- range, rem(value - range.first, 1) == 0, do: value
          {:ok, MapSet.new(values)}
        end

      [base, step_string] ->
        with {:ok, step} <- parse_step(step_string),
             {:ok, range} <- build_range(base, min, max, names, step) do
          values = for value <- range, rem(value - range.first, step) == 0, do: value
          {:ok, MapSet.new(values)}
        end

      _ ->
        {:error, :invalid_field}
    end
  end

  defp build_range(base, min, max, names, step) do
    cond do
      base in ["*", "?"] ->
        {:ok, min..max}

      String.contains?(base, "-") ->
        case String.split(base, "-", parts: 2) do
          [left, right] ->
            with {:ok, lower} <- parse_value(left, names, min, max),
                 {:ok, upper} <- parse_value(right, names, min, max) do
              if lower <= upper do
                {:ok, lower..upper}
              else
                {:error, :invalid_field}
              end
            end

          _ ->
            {:error, :invalid_field}
        end

      true ->
        case parse_value(base, names, min, max) do
          {:ok, value} ->
            if step > 1 do
              {:ok, value..max}
            else
              {:ok, value..value}
            end

          error ->
            error
        end
    end
  end

  defp parse_step(value) do
    case Integer.parse(value) do
      {step, ""} when step > 0 -> {:ok, step}
      _ -> {:error, :invalid_field}
    end
  end

  defp parse_value(value, names, min, max) do
    case Map.get(names, String.downcase(value)) do
      nil ->
        case Integer.parse(value) do
          {integer, ""} when integer >= min and integer <= max -> {:ok, integer}
          _ -> {:error, :invalid_field}
        end

      integer when integer >= min and integer <= max ->
        {:ok, integer}

      _ ->
        {:error, :invalid_field}
    end
  end

  defp normalize_weekday_set(set) do
    set
    |> Enum.map(fn
      7 -> 0
      value -> value
    end)
    |> MapSet.new()
  end

  defp month_names do
    %{
      "jan" => 1,
      "january" => 1,
      "feb" => 2,
      "february" => 2,
      "mar" => 3,
      "march" => 3,
      "apr" => 4,
      "april" => 4,
      "may" => 5,
      "jun" => 6,
      "june" => 6,
      "jul" => 7,
      "july" => 7,
      "aug" => 8,
      "august" => 8,
      "sep" => 9,
      "sept" => 9,
      "september" => 9,
      "oct" => 10,
      "october" => 10,
      "nov" => 11,
      "november" => 11,
      "dec" => 12,
      "december" => 12
    }
  end

  defp weekday_names do
    %{
      "sun" => 0,
      "sunday" => 0,
      "mon" => 1,
      "monday" => 1,
      "tue" => 2,
      "tues" => 2,
      "tuesday" => 2,
      "wed" => 3,
      "wednesday" => 3,
      "thu" => 4,
      "thur" => 4,
      "thurs" => 4,
      "thursday" => 4,
      "fri" => 5,
      "friday" => 5,
      "sat" => 6,
      "saturday" => 6
    }
  end
end
