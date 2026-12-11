from datetime import datetime, time, timedelta


def directory_days(first_session_day, last_session_day, session_timezone, host_timezone=None):
    if last_session_day < first_session_day:
        return []
    host_timezone = host_timezone or datetime.now().astimezone().tzinfo
    start = datetime.combine(first_session_day, time.min, tzinfo=session_timezone).astimezone(host_timezone)
    end = datetime.combine(last_session_day + timedelta(days=1), time.min,
                           tzinfo=session_timezone).astimezone(host_timezone)
    first_host_day = start.date()
    last_host_day = (end - timedelta(microseconds=1)).date()
    return [(first_host_day + timedelta(days=offset)).isoformat()
            for offset in range((last_host_day - first_host_day).days + 1)]
