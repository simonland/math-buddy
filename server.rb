require "json"
require "securerandom"
require "sqlite3"
require "webrick"
require "digest"
require "net/http"
require "uri"
require "openssl"
require "time"

ROOT = File.expand_path(__dir__)
DB_PATH = File.join(ROOT, "data", "math_buddy.db")
QUESTION_SOURCES_PATH = File.join(ROOT, "question_sources.json")
SESSION_DAYS = 30
HOST = ENV.fetch("HOST", "0.0.0.0")
PORT = ENV.fetch("PORT", "4567").to_i
ADMIN_KEY = ENV.fetch("ADMIN_KEY", "change-this-admin-key")

def ensure_data_dir
  Dir.mkdir(File.join(ROOT, "data")) unless Dir.exist?(File.join(ROOT, "data"))
end

def db
  Thread.current[:math_buddy_db] ||= begin
    ensure_data_dir
    conn = SQLite3::Database.new(DB_PATH)
    conn.results_as_hash = true
    conn
  end
end

def init_db!
  db.execute_batch(
    <<~SQL
      CREATE TABLE IF NOT EXISTS users (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        email TEXT NOT NULL UNIQUE,
        password_hash TEXT NOT NULL,
        salt TEXT NOT NULL,
        created_at TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS sessions (
        token TEXT PRIMARY KEY,
        user_id INTEGER NOT NULL,
        expires_at TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id)
      );

      CREATE TABLE IF NOT EXISTS user_settings (
        user_id INTEGER PRIMARY KEY,
        explain_level TEXT NOT NULL DEFAULT 'simple',
        add_mode INTEGER NOT NULL DEFAULT 0,
        question_api_url TEXT DEFAULT '',
        FOREIGN KEY (user_id) REFERENCES users(id)
      );

      CREATE TABLE IF NOT EXISTS served_questions (
        id TEXT PRIMARY KEY,
        user_id INTEGER NOT NULL,
        payload_json TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id)
      );

      CREATE TABLE IF NOT EXISTS attempts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id INTEGER NOT NULL,
        served_question_id TEXT NOT NULL,
        topic TEXT NOT NULL,
        type TEXT NOT NULL,
        difficulty INTEGER NOT NULL,
        question_text TEXT NOT NULL,
        correct_answer TEXT NOT NULL,
        student_answer TEXT NOT NULL,
        steps_json TEXT NOT NULL,
        explanation TEXT NOT NULL,
        correct INTEGER NOT NULL,
        timed_out INTEGER NOT NULL,
        mode TEXT NOT NULL,
        duration_seconds INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (user_id) REFERENCES users(id),
        FOREIGN KEY (served_question_id) REFERENCES served_questions(id)
      );
    SQL
  )
end

def parse_json_body(req)
  raw = req.body.to_s
  return {} if raw.empty?

  JSON.parse(raw)
rescue JSON::ParserError
  nil
end

def json(res, status, payload)
  res.status = status
  res["Content-Type"] = "application/json"
  res.body = JSON.generate(payload)
end

def pbkdf2_hash(password, salt)
  OpenSSL::PKCS5.pbkdf2_hmac(password, salt, 20_000, 32, "sha256").unpack1("H*")
end

def create_user!(name, email, password)
  salt = SecureRandom.hex(16)
  password_hash = pbkdf2_hash(password, salt)
  now = Time.now.utc.iso8601
  db.execute(
    "INSERT INTO users (name, email, password_hash, salt, created_at) VALUES (?, ?, ?, ?, ?)",
    [name, email.downcase.strip, password_hash, salt, now]
  )
  db.last_insert_row_id
end

def create_guest_user!(name)
  guest_name = name.to_s.strip
  guest_name = "Guest Student" if guest_name.empty?
  email = "guest-#{SecureRandom.uuid}@local.mathbuddy"
  password = SecureRandom.hex(16)
  user_id = create_user!(guest_name, email, password)
  [user_id, email]
end

def issue_session!(user_id)
  token = SecureRandom.hex(32)
  now = Time.now.utc
  expires = (now + (60 * 60 * 24 * SESSION_DAYS)).iso8601
  db.execute(
    "INSERT INTO sessions (token, user_id, expires_at, created_at) VALUES (?, ?, ?, ?)",
    [token, user_id, expires, now.iso8601]
  )
  token
end

def auth_token(req)
  header = req.header["authorization"]&.first.to_s
  header = req["Authorization"].to_s if header.empty?
  return nil unless header.start_with?("Bearer ")

  token = header.split(" ", 2)[1].to_s.strip
  return nil unless token.match?(/\A[0-9a-f]{64}\z/)

  token
end

def current_user(req)
  prune_expired_sessions!
  token = auth_token(req)
  return nil unless token

  row = db.get_first_row(
    "SELECT u.id, u.name, u.email, s.expires_at
     FROM sessions s
     JOIN users u ON u.id = s.user_id
     WHERE s.token = '#{token}'"
  )
  return nil unless row
  return nil if Time.parse(row["expires_at"]) < Time.now.utc

  { id: row["id"], name: row["name"], email: row["email"], token: token }
rescue ArgumentError
  nil
end

def delete_session!(token)
  db.execute("DELETE FROM sessions WHERE token = ?", [token])
end

def prune_expired_sessions!
  db.execute("DELETE FROM sessions WHERE expires_at < ?", [Time.now.utc.iso8601])
end

def admin_authorized?(req)
  key = req["X-Admin-Key"].to_s
  return false if key.empty?

  key == ADMIN_KEY
end

def upsert_settings!(user_id, explain_level:, add_mode:, question_api_url:)
  db.execute(
    <<~SQL,
      INSERT INTO user_settings (user_id, explain_level, add_mode, question_api_url)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(user_id)
      DO UPDATE SET
        explain_level = excluded.explain_level,
        add_mode = excluded.add_mode,
        question_api_url = excluded.question_api_url
    SQL
    [user_id, explain_level, add_mode ? 1 : 0, question_api_url.to_s]
  )
end

def get_settings(user_id)
  row = db.get_first_row("SELECT * FROM user_settings WHERE user_id = ?", [user_id])
  return { explain_level: "simple", add_mode: false, question_api_url: "" } unless row

  {
    explain_level: row["explain_level"],
    add_mode: row["add_mode"].to_i == 1,
    question_api_url: row["question_api_url"].to_s
  }
end

def normalize_api_question(raw)
  q = raw.transform_keys(&:to_s)
  prompt = q["prompt"].to_s.strip
  topic = q["topic"].to_s.strip
  return nil if prompt.empty? || topic.empty?

  {
    prompt: prompt,
    answer: q["answer"],
    topic: topic,
    type: q["type"].to_s.empty? ? "word" : q["type"].to_s,
    tier: q["tier"].to_s.empty? ? "mixed" : q["tier"].to_s,
    min_year: q["minYear"] || q["min_year"] || 7,
    difficulty: (q["difficulty"] || 2).to_i,
    steps: Array(q["steps"]).map(&:to_s).reject(&:empty?),
    explanation: q["explanation"].to_s
  }
end

def load_question_sources
  return [] unless File.exist?(QUESTION_SOURCES_PATH)

  raw = JSON.parse(File.read(QUESTION_SOURCES_PATH))
  return [] unless raw.is_a?(Array)

  raw.select { |src| src.is_a?(Hash) && src["url"].to_s != "" }
rescue JSON::ParserError
  []
end

def fetch_external_questions(year:, subject:, source_urls:)
  all = []
  source_urls.each do |source|
    uri = URI.parse(source["url"])
    params = URI.decode_www_form(uri.query.to_s)
    params << ["year", year.to_s]
    params << ["subject", subject]
    uri.query = URI.encode_www_form(params)

    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 2
    http.read_timeout = 3
    req = Net::HTTP::Get.new(uri.request_uri)
    resp = http.request(req)
    next unless resp.code.to_i.between?(200, 299)

    parsed = JSON.parse(resp.body)
    bucket = parsed.is_a?(Hash) ? parsed["questions"] : parsed
    next unless bucket.is_a?(Array)

    bucket.each do |item|
      next unless item.is_a?(Hash)
      normalized = normalize_api_question(item)
      all << normalized if normalized
    end
  rescue StandardError
    next
  end
  all
end

LOCAL_TEMPLATES = [
  {
    key: "alg_linear_1",
    topic: "Algebra",
    type: "core",
    tier: "foundation",
    min_year: 8,
    build: lambda do |difficulty|
      x = rand(2..9)
      m = rand(2..(6 + difficulty))
      c = rand(1..12)
      rhs = (m * x) + c
      {
        prompt: "Solve: #{m}x + #{c} = #{rhs}",
        answer: x.to_s,
        steps: [
          "Subtract #{c} from both sides: #{m}x = #{rhs - c}",
          "Divide both sides by #{m}: x = #{(rhs - c) / m}"
        ],
        explanation: "Undo operations in reverse order: subtract first, then divide."
      }
    end
  },
  {
    key: "pct_discount_1",
    topic: "Percentages",
    type: "word",
    tier: "foundation",
    min_year: 7,
    build: lambda do |_difficulty|
      original = rand(30..180)
      pct = [10, 15, 20, 25, 30].sample
      discount = (original * pct) / 100.0
      final_price = (original - discount).round(2)
      {
        prompt: "A hoodie costs £#{original}. It is reduced by #{pct}%. What is the new price?",
        answer: format("%.2f", final_price),
        steps: [
          "Find #{pct}% of #{original}: #{discount}",
          "Subtract discount: #{original} - #{discount} = #{final_price}"
        ],
        explanation: "Discount questions are always find percent, then subtract."
      }
    end
  },
  {
    key: "ratio_share_1",
    topic: "Ratio",
    type: "word",
    tier: "foundation",
    min_year: 8,
    build: lambda do |difficulty|
      a = rand(1..(4 + difficulty))
      b = rand(2..(6 + difficulty))
      total = (a + b) * rand(3..8)
      a_share = (a.to_f / (a + b) * total).round(2)
      {
        prompt: "Sweets are shared in the ratio #{a}:#{b}. There are #{total} sweets in total. How many does the first person get?",
        answer: a_share.to_s,
        steps: [
          "Total parts = #{a + b}",
          "One part = #{total} / #{a + b} = #{(total.to_f / (a + b)).round(2)}",
          "First person gets #{a} parts"
        ],
        explanation: "Turn ratio into total parts, find one part, then scale up."
      }
    end
  },
  {
    key: "area_triangle_1",
    topic: "Area",
    type: "core",
    tier: "foundation",
    min_year: 7,
    build: lambda do |difficulty|
      base = rand(4..(14 + difficulty))
      height = rand(3..(12 + difficulty))
      area = ((base * height) / 2.0).round(2)
      {
        prompt: "Find the area of a triangle with base #{base} cm and height #{height} cm.",
        answer: area.to_s,
        steps: [
          "Use area of triangle = (base x height) / 2",
          "(#{base} x #{height}) / 2 = #{area}"
        ],
        explanation: "Always write and substitute the formula before calculating."
      }
    end
  },
  {
    key: "prob_fraction_1",
    topic: "Probability",
    type: "word",
    tier: "foundation",
    min_year: 9,
    build: lambda do |_difficulty|
      red = rand(2..9)
      blue = rand(2..9)
      total = red + blue
      {
        prompt: "A bag has #{red} red counters and #{blue} blue counters. What is the probability of picking a red counter? Give a fraction.",
        answer: "#{red}/#{total}",
        steps: [
          "Total counters = #{total}",
          "Probability(red) = #{red}/#{total}"
        ],
        explanation: "Probability = favorable outcomes divided by total outcomes."
      }
    end
  },
  {
    key: "frac_add_1",
    topic: "Fractions",
    type: "core",
    tier: "foundation",
    min_year: 7,
    build: lambda do |_difficulty|
      a = rand(1..5)
      b = rand((a + 1)..9)
      c = rand(1..5)
      d = rand((c + 1)..9)
      lcm = b.lcm(d)
      n1 = a * (lcm / b)
      n2 = c * (lcm / d)
      sum = n1 + n2
      g = sum.gcd(lcm)
      {
        prompt: "Work out: #{a}/#{b} + #{c}/#{d}. Give your answer in simplest form.",
        answer: "#{sum / g}/#{lcm / g}",
        steps: [
          "Find common denominator: LCM(#{b}, #{d}) = #{lcm}.",
          "Convert fractions: #{a}/#{b} = #{n1}/#{lcm}, #{c}/#{d} = #{n2}/#{lcm}.",
          "Add numerators: #{n1} + #{n2} = #{sum}.",
          "Simplify #{sum}/#{lcm} to #{sum / g}/#{lcm / g}."
        ],
        explanation: "Use a common denominator, add numerators, then simplify."
      }
    end
  },
  {
    key: "seq_arithmetic_1",
    topic: "Sequences",
    type: "core",
    tier: "foundation",
    min_year: 8,
    build: lambda do |_difficulty|
      a = rand(2..7)
      d = rand(2..6)
      n = rand(10..20)
      nth = a + ((n - 1) * d)
      {
        prompt: "An arithmetic sequence starts #{a}, #{a + d}, #{a + (2 * d)}, ... Find the #{n}th term.",
        answer: nth.to_s,
        steps: [
          "Common difference is #{d}.",
          "Use nth term formula: a + (n-1)d.",
          "#{a} + (#{n}-1) x #{d} = #{nth}."
        ],
        explanation: "For arithmetic sequences, use first term plus repeated common difference."
      }
    end
  },
  {
    key: "pythag_hyp_1",
    topic: "Pythagoras",
    type: "core",
    tier: "foundation",
    min_year: 9,
    build: lambda do |_difficulty|
      a = rand(3..9)
      b = rand(4..10)
      c = Math.sqrt((a * a) + (b * b)).round(2)
      {
        prompt: "A right triangle has shorter sides #{a} cm and #{b} cm. Find the hypotenuse.",
        answer: c.to_s,
        steps: [
          "Use a² + b² = c².",
          "#{a}² + #{b}² = #{(a * a) + (b * b)}.",
          "c = √#{(a * a) + (b * b)} = #{c}."
        ],
        explanation: "Pythagoras applies in right-angled triangles to connect the three sides."
      }
    end
  },
  {
    key: "ineq_linear_1",
    topic: "Inequalities",
    type: "core",
    tier: "foundation",
    min_year: 9,
    build: lambda do |_difficulty|
      x = rand(2..9)
      m = rand(2..6)
      c = rand(1..9)
      rhs = (m * x) + c
      bound = (rhs - c).to_f / m
      {
        prompt: "Solve the inequality: #{m}x + #{c} > #{rhs}",
        answer: "x > #{bound}",
        steps: [
          "Subtract #{c} from both sides: #{m}x > #{rhs - c}.",
          "Divide by #{m}: x > #{bound}."
        ],
        explanation: "Solve inequalities like equations, but keep the inequality sign direction unless dividing by a negative."
      }
    end
  },
  {
    key: "graph_linear_sub_1",
    topic: "Linear Graphs",
    type: "core",
    tier: "foundation",
    min_year: 9,
    build: lambda do |_difficulty|
      m = rand(2..6)
      c = rand(-5..6)
      x = rand(1..6)
      y = (m * x) + c
      {
        prompt: "For the line y = #{m}x #{c >= 0 ? '+' : '-'} #{c.abs}, find y when x = #{x}.",
        answer: y.to_s,
        steps: [
          "Substitute x = #{x} into y = mx + c.",
          "y = #{m}(#{x}) #{c >= 0 ? '+' : '-'} #{c.abs}.",
          "y = #{y}."
        ],
        explanation: "Use substitution directly into y = mx + c to get the corresponding y-value."
      }
    end
  },
  {
    key: "simul_elim_1",
    topic: "Simultaneous Equations",
    type: "core",
    tier: "higher",
    min_year: 9,
    build: lambda do |_difficulty|
      x = rand(2..7)
      y = rand(1..6)
      a1 = rand(1..3)
      b1 = rand(2..5)
      a2 = rand(2..5)
      b2 = rand(1..3)
      c1 = (a1 * x) + (b1 * y)
      c2 = (a2 * x) + (b2 * y)
      {
        prompt: "Solve simultaneously: #{a1}x + #{b1}y = #{c1} and #{a2}x + #{b2}y = #{c2}",
        answer: "x=#{x}, y=#{y}",
        steps: [
          "Multiply one equation to align x or y coefficients.",
          "Subtract equations to eliminate one variable.",
          "Substitute back to find the second variable."
        ],
        explanation: "Use elimination: align one coefficient, eliminate, solve one variable, then substitute."
      }
    end
  },
  {
    key: "quad_factor_1",
    topic: "Quadratics",
    type: "core",
    tier: "higher",
    min_year: 10,
    build: lambda do |_difficulty|
      p = rand(2..6)
      q = rand(2..8)
      q = rand(2..8) while q == p
      sum = p + q
      product = p * q
      {
        prompt: "Solve: x² - #{sum}x + #{product} = 0",
        answer: "#{p} or #{q}",
        steps: [
          "Find two numbers that multiply to #{product} and add to #{sum}.",
          "Factorise: (x - #{p})(x - #{q}) = 0.",
          "So x = #{p} or x = #{q}."
        ],
        explanation: "For factorisable quadratics, use product and sum to split the middle term."
      }
    end
  },
  {
    key: "trig_soh_1",
    topic: "Trigonometry",
    type: "word",
    tier: "higher",
    min_year: 10,
    build: lambda do |_difficulty|
      opposite = rand(4..12)
      hyp = opposite + rand(2..8)
      sin_val = (opposite.to_f / hyp).round(3)
      angle = (Math.asin(opposite.to_f / hyp) * 180 / Math::PI).round(1)
      {
        prompt: "In a right triangle, opposite = #{opposite} cm and hypotenuse = #{hyp} cm. Find angle θ in degrees.",
        answer: angle.to_s,
        steps: [
          "Use sin(θ) = opposite / hypotenuse = #{sin_val}.",
          "θ = sin⁻¹(#{sin_val}).",
          "θ ≈ #{angle}°."
        ],
        explanation: "Choose SOH because opposite and hypotenuse are given, then use inverse sine."
      }
    end
  },
  {
    key: "circle_centre_arc_1",
    topic: "Circle Theorems",
    type: "word",
    tier: "higher",
    min_year: 10,
    build: lambda do |_difficulty|
      angle = rand(35..75)
      at_circumference = (angle / 2.0).round(1)
      {
        prompt: "The angle at the centre of a circle is #{angle}°. Find the angle at the circumference subtended by the same arc.",
        answer: at_circumference.to_s,
        steps: [
          "Use circle theorem: angle at centre = 2 x angle at circumference.",
          "So angle at circumference = #{angle} / 2.",
          "Answer = #{at_circumference}°."
        ],
        explanation: "For the same arc, the angle at the centre is double the angle at the circumference."
      }
    end
  }
]

LOCAL_TEMPLATES.concat(
  [
    {
      key: "alg_brackets_1",
      topic: "Algebra",
      type: "core",
      tier: "foundation",
      min_year: 9,
      build: lambda do |_difficulty|
        a = rand(2..6)
        b = rand(1..7)
        x = rand(2..9)
        rhs = a * (x + b)
        prompt = "Solve: #{a}(x + #{b}) = #{rhs}"
        {
          prompt: prompt,
          answer: x.to_s,
          steps: [
            "Expand bracket: #{a}x + #{a * b} = #{a * x + a * b}.",
            "Rearrange to isolate x.",
            "x = #{x}."
          ],
          explanation: "Expand the bracket first, then solve the resulting linear equation."
        }
      end
    },
    {
      key: "pct_increase_1",
      topic: "Percentages",
      type: "word",
      tier: "foundation",
      min_year: 9,
      build: lambda do |_difficulty|
        amount = rand(40..220)
        pct = [5, 10, 15, 20, 25].sample
        result = (amount * (1 + pct / 100.0)).round(2)
        {
          prompt: "A value of £#{amount} increases by #{pct}%. What is the new value?",
          answer: format("%.2f", result),
          steps: [
            "Multiplier = 1 + #{pct}/100 = #{(1 + pct / 100.0).round(2)}.",
            "New value = #{amount} x #{(1 + pct / 100.0).round(2)} = #{result}."
          ],
          explanation: "Use percentage multiplier for increase problems."
        }
      end
    },
    {
      key: "quad_complete_square_1",
      topic: "Quadratics",
      type: "core",
      tier: "higher",
      min_year: 11,
      build: lambda do |_difficulty|
        h = rand(2..7)
        k = rand(1..8)
        {
          prompt: "Solve by completing the square: x² - #{2 * h}x + #{(h * h) - k} = 0",
          answer: "#{h - Math.sqrt(k).round(3)} or #{h + Math.sqrt(k).round(3)}",
          steps: [
            "Rewrite as (x - #{h})² - #{k} = 0.",
            "(x - #{h})² = #{k}.",
            "x = #{h} ± √#{k}."
          ],
          explanation: "Complete the square to convert to a perfect square form."
        }
      end
    }
  ]
).freeze

def topic_accuracy(user_id)
  rows = db.execute(
    "SELECT topic, SUM(correct) AS correct_count, COUNT(*) AS attempts
     FROM attempts
     WHERE user_id = ?
     GROUP BY topic",
    [user_id]
  )
  stats = {}
  rows.each do |r|
    attempts = r["attempts"].to_i
    correct = r["correct_count"].to_i
    stats[r["topic"]] = attempts.zero? ? 0.0 : (correct.to_f / attempts)
  end
  stats
end

def choose_topic_for_user(user_id, topics)
  uniq_topics = topics.uniq
  return "Algebra" if uniq_topics.empty?
  acc = topic_accuracy(user_id)
  recent_wrong = recent_wrong_counts(user_id, 20)
  weighted = uniq_topics.map do |topic|
    accuracy = acc[topic]
    base = if accuracy.nil?
             3
           else
             [[(1.0 - accuracy) * 7, 1].max.round, 1].max
           end
    base + (recent_wrong[topic] || 0) * 2
  end
  total = weighted.sum
  roll = rand * total
  uniq_topics.each_with_index do |topic, idx|
    roll -= weighted[idx]
    return topic if roll <= 0
  end
  uniq_topics.last
end

def weakest_topic(user_id)
  rows = db.execute(
    "SELECT topic, SUM(correct) AS correct_count, COUNT(*) AS attempts
     FROM attempts
     WHERE user_id = ?
     GROUP BY topic
     HAVING COUNT(*) >= 3",
    [user_id]
  )
  return nil if rows.empty?

  rows.min_by do |r|
    attempts = r["attempts"].to_i
    correct = r["correct_count"].to_i
    attempts.zero? ? 1.0 : (correct.to_f / attempts)
  end&.fetch("topic", nil)
end

def recent_wrong_counts(user_id, limit = 20)
  rows = db.execute(
    "SELECT topic, COUNT(*) AS wrong_count
     FROM (
       SELECT topic FROM attempts
       WHERE user_id = ? AND correct = 0
       ORDER BY id DESC
       LIMIT ?
     )
     GROUP BY topic",
    [user_id, limit]
  )
  result = {}
  rows.each { |r| result[r["topic"]] = r["wrong_count"].to_i }
  result
end

def recent_template_keys(user_id, limit = 10)
  rows = db.execute(
    "SELECT payload_json FROM served_questions WHERE user_id = ? ORDER BY created_at DESC LIMIT ?",
    [user_id, limit]
  )
  keys = []
  rows.each do |row|
    begin
      payload = JSON.parse(row["payload_json"])
      keys << payload["template_key"] if payload["template_key"].to_s != ""
    rescue JSON::ParserError
      next
    end
  end
  keys
end

def prompt_fingerprint(prompt)
  prompt.to_s.downcase.gsub(/\d+(\.\d+)?/, "#").gsub(/\s+/, " ").strip
end

def recent_prompt_fingerprints(user_id, limit = 12)
  rows = db.execute(
    "SELECT payload_json FROM served_questions WHERE user_id = ? ORDER BY created_at DESC LIMIT ?",
    [user_id, limit]
  )
  fps = []
  rows.each do |row|
    begin
      payload = JSON.parse(row["payload_json"])
      fps << prompt_fingerprint(payload["prompt"])
    rescue JSON::ParserError
      next
    end
  end
  fps
end

def adaptive_difficulty(user_id, mode, tier, difficulty_pref)
  if difficulty_pref == "low"
    return 1
  elsif difficulty_pref == "medium"
    return tier == "higher" ? 2 : 2
  elsif difficulty_pref == "high"
    return tier == "foundation" ? 2 : 4
  end

  row = db.get_first_row(
    "SELECT SUM(correct) AS correct_count, COUNT(*) AS attempts FROM attempts WHERE user_id = ?",
    [user_id]
  )
  attempts = row["attempts"].to_i
  return mode == "exam" ? 2 : (tier == "higher" ? 2 : 1) if attempts < 6

  accuracy = row["correct_count"].to_i.to_f / attempts
  base = if accuracy > 0.8
           3
         elsif accuracy > 0.6
           2
         else
           1
         end
  tuned = mode == "exam" ? [base + 1, 4].min : base
  tier == "higher" ? [tuned + 1, 4].min : tuned
end

def recommended_seconds(question)
  base = 70
  base += 35 if question[:type] == "word"
  base += question[:difficulty].to_i * 20
  base
end

def next_question_for(user_id:, year:, subject:, focus:, mode:, tier:, topic:, difficulty_pref:, question_api_url: "")
  year = [[year.to_i, 9].max, 11].min
  difficulty = adaptive_difficulty(user_id, mode, tier, difficulty_pref)
  sources = load_question_sources
  unless question_api_url.to_s.strip.empty?
    sources = [{ "url" => question_api_url.to_s.strip }] + sources
  end
  external = fetch_external_questions(year: year, subject: subject, source_urls: sources)
  filtered_external = external.select { |q| q[:min_year].to_i <= year.to_i }
  if tier == "foundation"
    filtered_external = filtered_external.select { |q| q[:tier] != "higher" }
  elsif tier == "higher"
    filtered_external = filtered_external.select { |q| q[:tier] != "foundation" }
  end
  filtered_external = filtered_external.select { |q| q[:topic] == topic } unless topic == "mixed"

  local_candidates = LOCAL_TEMPLATES.select { |t| t[:min_year] <= year.to_i }
  if tier == "foundation"
    local_candidates = local_candidates.select { |t| t[:tier] != "higher" }
  elsif tier == "higher"
    local_candidates = local_candidates.select { |t| t[:tier] != "foundation" }
  end
  requested_topic = topic
  local_candidates = local_candidates.select { |t| t[:topic] == topic } unless topic == "mixed"
  topic_fallback = false
  if local_candidates.empty?
    topic_fallback = (requested_topic != "mixed")
    local_candidates = LOCAL_TEMPLATES.select { |t| t[:min_year] <= year.to_i }
    local_candidates = local_candidates.select { |t| t[:tier] != "higher" } if tier == "foundation"
    local_candidates = local_candidates.select { |t| t[:tier] != "foundation" } if tier == "higher"
  end
  topics = local_candidates.map { |t| t[:topic] } + filtered_external.map { |q| q[:topic] }
  chosen_topic = choose_topic_for_user(user_id, topics)
  weak = weakest_topic(user_id)
  recent_wrong = recent_wrong_counts(user_id, 20)
  hot_wrong_topic = recent_wrong.max_by { |_k, v| v }&.first
  if topic == "mixed"
    chosen_topic = hot_wrong_topic if hot_wrong_topic && topics.include?(hot_wrong_topic) && rand < 0.5
    chosen_topic = weak if weak && topics.include?(weak) && rand < 0.35
  end

  external_pool = filtered_external.select { |q| q[:topic] == chosen_topic }
  topic_scoped_local = local_candidates.select { |t| t[:topic] == chosen_topic }
  local_pool = topic_scoped_local.dup
  seen_keys = recent_template_keys(user_id, 8)
  last_key = seen_keys.first
  seen_fps = recent_prompt_fingerprints(user_id, 12)

  if focus == "word"
    external_pool = external_pool.select { |q| q[:type] == "word" }
    local_pool = local_pool.select { |t| t[:type] == "word" }
  elsif focus == "core"
    external_pool = external_pool.select { |q| q[:type] == "core" }
    local_pool = local_pool.select { |t| t[:type] == "core" }
  end
  unless local_pool.empty?
    filtered_pool = local_pool.reject { |t| seen_keys.include?(t[:key]) }
    if filtered_pool.empty?
      filtered_pool = local_pool.reject { |t| t[:key] == last_key }
    end
    local_pool = filtered_pool.empty? ? local_pool : filtered_pool
  end

  filtered_external_pool = external_pool.reject { |q| seen_fps.include?(prompt_fingerprint(q[:prompt])) }
  external_pool = filtered_external_pool unless filtered_external_pool.empty?
  local_pool = topic_scoped_local if local_pool.empty?

  chosen =
    if !external_pool.empty? && rand < 0.65
      q = external_pool.sample
      {
        prompt: q[:prompt],
        answer: q[:answer].to_s,
        topic: q[:topic],
        type: q[:type],
        template_key: "external_#{Digest::SHA1.hexdigest(prompt_fingerprint(q[:prompt]))[0, 12]}",
        tier: q[:tier] || tier,
        difficulty: q[:difficulty].to_i > 0 ? q[:difficulty].to_i : difficulty,
        steps: q[:steps].empty? ? ["No steps supplied by source."] : q[:steps],
        explanation: q[:explanation].empty? ? "No detailed explanation supplied by source." : q[:explanation]
      }
    else
      template = (local_pool.empty? ? local_candidates : local_pool).sample
      built = template[:build].call(difficulty)
      {
        prompt: built[:prompt],
        answer: built[:answer].to_s,
        topic: template[:topic],
        type: template[:type],
        template_key: template[:key],
        tier: template[:tier],
        difficulty: difficulty,
        steps: built[:steps],
        explanation: built[:explanation]
      }
    end

  chosen[:recommended_seconds] = recommended_seconds(chosen)
  chosen[:focus_reason] =
    if topic_fallback
      "Requested topic is not available for year #{year} and tier #{tier}, so a close GCSE topic was chosen."
    elsif topic != "mixed"
      "Topic focus: #{topic}. Difficulty still adapts to progress."
    elsif hot_wrong_topic && hot_wrong_topic == chosen[:topic]
      "Learning focus: we selected #{chosen[:topic]} because recent mistakes were concentrated there."
    elsif weak && weak == chosen[:topic]
      "Adaptive focus: practicing #{chosen[:topic]} because recent accuracy is lower there."
    else
      "Adaptive mix: balancing current strengths and weaker topics."
    end
  chosen
end

def compare_answers(expected, given)
  exp = expected.to_s.strip
  got = given.to_s.strip
  return false if got.empty?

  if exp.match?(/\Ax=\s*-?\d+(\.\d+)?,\s*y=\s*-?\d+(\.\d+)?\z/i)
    exp_full = exp.scan(/-?\d+(?:\.\d+)?/).map(&:to_f)
    got_full = got.scan(/-?\d+(?:\.\d+)?/).map(&:to_f)
    return false unless exp_full.length == 2 && got_full.length == 2
    return (exp_full[0] - got_full[0]).abs < 0.01 && (exp_full[1] - got_full[1]).abs < 0.01
  end

  exp_num = Float(exp) rescue nil
  got_num = Float(got.gsub("£", "")) rescue nil
  if exp_num && got_num
    return (exp_num - got_num).abs < 0.01
  end

  normalize = ->(v) { v.gsub(/\s+/, "").tr("÷", "/").downcase }
  normalize.call(exp) == normalize.call(got)
end

def save_served_question!(user_id, payload)
  id = SecureRandom.uuid
  now = Time.now.utc.iso8601
  db.execute(
    "INSERT INTO served_questions (id, user_id, payload_json, created_at) VALUES (?, ?, ?, ?)",
    [id, user_id, JSON.generate(payload), now]
  )
  id
end

def lookup_served_question(user_id, served_question_id)
  row = db.get_first_row(
    "SELECT payload_json FROM served_questions WHERE id = ? AND user_id = ?",
    [served_question_id, user_id]
  )
  return nil unless row

  JSON.parse(row["payload_json"])
end

def store_attempt!(user_id, served_question_id, question, student_answer, correct, timed_out, mode, duration_seconds)
  db.execute(
    <<~SQL,
      INSERT INTO attempts (
        user_id, served_question_id, topic, type, difficulty, question_text, correct_answer,
        student_answer, steps_json, explanation, correct, timed_out, mode, duration_seconds, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    SQL
    [
      user_id,
      served_question_id,
      question["topic"].to_s,
      question["type"].to_s,
      question["difficulty"].to_i,
      question["prompt"].to_s,
      question["answer"].to_s,
      student_answer.to_s,
      JSON.generate(Array(question["steps"])),
      question["explanation"].to_s,
      correct ? 1 : 0,
      timed_out ? 1 : 0,
      mode.to_s,
      duration_seconds.to_i,
      Time.now.utc.iso8601
    ]
  )
end

def progress_payload(user_id)
  totals = db.get_first_row(
    "SELECT COUNT(*) AS attempted, SUM(correct) AS correct FROM attempts WHERE user_id = ?",
    [user_id]
  )
  attempted = totals["attempted"].to_i
  correct = totals["correct"].to_i
  accuracy = attempted.zero? ? 0 : ((correct.to_f / attempted) * 100).round

  topics = {}
  db.execute(
    "SELECT topic, COUNT(*) AS attempted, SUM(correct) AS correct FROM attempts WHERE user_id = ? GROUP BY topic",
    [user_id]
  ).each do |row|
    t_attempted = row["attempted"].to_i
    t_correct = row["correct"].to_i
    topics[row["topic"]] = {
      attempted: t_attempted,
      correct: t_correct,
      accuracy: t_attempted.zero? ? 0 : ((t_correct.to_f / t_attempted) * 100).round
    }
  end

  weak = topics.sort_by { |_topic, stats| stats[:accuracy] }.first(3).map(&:first)
  { attempted: attempted, correct: correct, accuracy: accuracy, topics: topics, weak_topics: weak }
end

def history_payload(user_id, limit)
  rows = db.execute(
    "SELECT id, topic, type, difficulty, question_text, correct_answer, student_answer,
            steps_json, explanation, correct, timed_out, mode, created_at
     FROM attempts
     WHERE user_id = ?
     ORDER BY id DESC
     LIMIT ?",
    [user_id, limit]
  )

  rows.map do |row|
    {
      id: row["id"],
      topic: row["topic"],
      type: row["type"],
      difficulty: row["difficulty"].to_i,
      prompt: row["question_text"],
      answer: row["correct_answer"],
      student_answer: row["student_answer"],
      steps: JSON.parse(row["steps_json"]),
      explanation: row["explanation"],
      correct: row["correct"].to_i == 1,
      timed_out: row["timed_out"].to_i == 1,
      mode: row["mode"],
      created_at: row["created_at"]
    }
  end
end

def admin_overview_payload
  now = Time.now.utc.iso8601
  prune_expired_sessions!

  totals = db.get_first_row(
    "SELECT COUNT(*) AS users_count FROM users"
  )
  attempt_totals = db.get_first_row(
    "SELECT COUNT(*) AS attempts_count, SUM(correct) AS correct_count FROM attempts"
  )
  today_start = Time.now.utc.strftime("%Y-%m-%dT00:00:00Z")
  today_totals = db.get_first_row(
    "SELECT COUNT(*) AS attempts_today, SUM(correct) AS correct_today FROM attempts WHERE created_at >= ?",
    [today_start]
  )

  active_sessions = db.execute(
    "SELECT u.id, u.name, u.email, s.created_at, s.expires_at
     FROM sessions s
     JOIN users u ON u.id = s.user_id
     WHERE s.expires_at >= ?
     ORDER BY s.created_at DESC
     LIMIT 200",
    [now]
  ).map do |row|
    {
      user_id: row["id"],
      name: row["name"],
      email: row["email"],
      signed_in_at: row["created_at"],
      expires_at: row["expires_at"]
    }
  end

  top_users = db.execute(
    "SELECT u.id, u.name, u.email, COUNT(a.id) AS attempts, SUM(a.correct) AS correct
     FROM users u
     LEFT JOIN attempts a ON a.user_id = u.id
     GROUP BY u.id, u.name, u.email
     ORDER BY attempts DESC
     LIMIT 20"
  ).map do |row|
    attempts = row["attempts"].to_i
    correct = row["correct"].to_i
    {
      user_id: row["id"],
      name: row["name"],
      email: row["email"],
      attempts: attempts,
      accuracy: attempts.zero? ? 0 : ((correct.to_f / attempts) * 100).round
    }
  end

  recent_attempts = db.execute(
    "SELECT a.id, u.name, u.email, a.topic, a.mode, a.correct, a.timed_out, a.created_at
     FROM attempts a
     JOIN users u ON u.id = a.user_id
     ORDER BY a.id DESC
     LIMIT 50"
  ).map do |row|
    {
      id: row["id"],
      name: row["name"],
      email: row["email"],
      topic: row["topic"],
      mode: row["mode"],
      correct: row["correct"].to_i == 1,
      timed_out: row["timed_out"].to_i == 1,
      created_at: row["created_at"]
    }
  end

  attempts_count = attempt_totals["attempts_count"].to_i
  correct_count = attempt_totals["correct_count"].to_i
  attempts_today = today_totals["attempts_today"].to_i
  correct_today = today_totals["correct_today"].to_i

  {
    users_count: totals["users_count"].to_i,
    attempts_count: attempts_count,
    overall_accuracy: attempts_count.zero? ? 0 : ((correct_count.to_f / attempts_count) * 100).round,
    attempts_today: attempts_today,
    accuracy_today: attempts_today.zero? ? 0 : ((correct_today.to_f / attempts_today) * 100).round,
    active_sessions_count: active_sessions.length,
    active_sessions: active_sessions,
    top_users: top_users,
    recent_attempts: recent_attempts
  }
end

init_db!

server = WEBrick::HTTPServer.new(
  Port: PORT,
  BindAddress: HOST,
  AccessLog: [],
  Logger: WEBrick::Log.new($stdout, WEBrick::Log::WARN)
)

trap("INT") { server.shutdown }
trap("TERM") { server.shutdown }

server.mount_proc("/api/health") do |_req, res|
  json(res, 200, { ok: true, now: Time.now.utc.iso8601 })
end

server.mount_proc("/api/auth/signup") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "POST"
  body = parse_json_body(req)
  next json(res, 400, { error: "Invalid JSON body" }) if body.nil?

  name = body["name"].to_s.strip
  email = body["email"].to_s.strip.downcase
  password = body["password"].to_s

  if name.empty? || email.empty? || password.length < 8
    next json(res, 422, { error: "name, email and password(8+) are required" })
  end

  begin
    user_id = create_user!(name, email, password)
    token = issue_session!(user_id)
    upsert_settings!(user_id, explain_level: "simple", add_mode: false, question_api_url: "")
    json(res, 201, { token: token, user: { id: user_id, name: name, email: email } })
  rescue SQLite3::ConstraintException
    json(res, 409, { error: "Email already exists" })
  end
end

server.mount_proc("/api/auth/login") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "POST"
  body = parse_json_body(req)
  next json(res, 400, { error: "Invalid JSON body" }) if body.nil?

  email = body["email"].to_s.strip.downcase
  password = body["password"].to_s
  row = db.get_first_row("SELECT * FROM users WHERE email = ?", [email])
  next json(res, 401, { error: "Invalid credentials" }) unless row

  hashed = pbkdf2_hash(password, row["salt"])
  next json(res, 401, { error: "Invalid credentials" }) unless hashed == row["password_hash"]

  token = issue_session!(row["id"])
  json(res, 200, { token: token, user: { id: row["id"], name: row["name"], email: row["email"] } })
end

server.mount_proc("/api/auth/guest") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "POST"
  body = parse_json_body(req)
  next json(res, 400, { error: "Invalid JSON body" }) if body.nil?

  name = body["name"].to_s
  user_id, email = create_guest_user!(name)
  token = issue_session!(user_id)
  upsert_settings!(user_id, explain_level: "simple", add_mode: false, question_api_url: "")
  json(
    res,
    201,
    {
      token: token,
      user: { id: user_id, name: name.to_s.strip.empty? ? "Guest Student" : name.to_s.strip, email: email, guest: true }
    }
  )
end

server.mount_proc("/api/auth/logout") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "POST"
  token = auth_token(req)
  delete_session!(token) if token
  json(res, 200, { ok: true })
end

server.mount_proc("/api/admin/overview") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "GET"
  next json(res, 401, { error: "Unauthorized" }) unless admin_authorized?(req)

  json(res, 200, admin_overview_payload)
end

server.mount_proc("/api/me") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "GET"
  user = current_user(req)
  next json(res, 401, { error: "Unauthorized" }) unless user

  settings = get_settings(user[:id])
  json(res, 200, { user: { id: user[:id], name: user[:name], email: user[:email] }, settings: settings })
end

server.mount_proc("/api/settings") do |req, res|
  user = current_user(req)
  next json(res, 401, { error: "Unauthorized" }) unless user

  if req.request_method == "GET"
    next json(res, 200, get_settings(user[:id]))
  end
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "POST"

  body = parse_json_body(req)
  next json(res, 400, { error: "Invalid JSON body" }) if body.nil?
  explain = body["explain_level"].to_s
  explain = "simple" unless %w[simple detailed].include?(explain)
  add_mode = !!body["add_mode"]
  api_url = body["question_api_url"].to_s.strip
  upsert_settings!(user[:id], explain_level: explain, add_mode: add_mode, question_api_url: api_url)
  json(res, 200, { ok: true })
end

server.mount_proc("/api/progress") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "GET"
  user = current_user(req)
  next json(res, 401, { error: "Unauthorized" }) unless user
  json(res, 200, progress_payload(user[:id]))
end

server.mount_proc("/api/history") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "GET"
  user = current_user(req)
  next json(res, 401, { error: "Unauthorized" }) unless user
  limit = [[req.query["limit"].to_i, 1].max, 50].min
  limit = 5 if req.query["limit"].to_s.empty?
  json(res, 200, { items: history_payload(user[:id], limit) })
end

server.mount_proc("/api/questions/next") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "GET"
  user = current_user(req)
  next json(res, 401, { error: "Unauthorized" }) unless user

  year = req.query["year"].to_i
  subject = req.query["subject"].to_s
  focus = req.query["focus"].to_s
  mode = req.query["mode"].to_s
  tier = req.query["tier"].to_s
  topic = req.query["topic"].to_s
  difficulty_pref = req.query["difficulty"].to_s
  settings = get_settings(user[:id])

  if ![9, 10, 11].include?(year) || subject.empty?
    next json(res, 422, { error: "year must be 9, 10, or 11, and subject is required" })
  end
  focus = "mixed" unless %w[mixed word core].include?(focus)
  mode = "practice" unless %w[practice exam].include?(mode)
  tier = "mixed" unless %w[mixed foundation higher].include?(tier)
  topic = "mixed" if topic.empty?
  difficulty_pref = "adaptive" unless %w[adaptive low medium high].include?(difficulty_pref)

  question = next_question_for(
    user_id: user[:id],
    year: year,
    subject: subject,
    focus: focus,
    mode: mode,
    tier: tier,
    topic: topic,
    difficulty_pref: difficulty_pref,
    question_api_url: settings[:question_api_url]
  )
  served_id = save_served_question!(user[:id], question)
  json(
    res,
    200,
    {
      served_question_id: served_id,
      prompt: question[:prompt],
      topic: question[:topic],
      type: question[:type],
      difficulty: question[:difficulty],
      tier: question[:tier],
      steps: question[:steps],
      explanation: question[:explanation],
      recommended_seconds: question[:recommended_seconds],
      focus_reason: question[:focus_reason]
    }
  )
end

server.mount_proc("/api/attempts") do |req, res|
  next json(res, 405, { error: "Method not allowed" }) unless req.request_method == "POST"
  user = current_user(req)
  next json(res, 401, { error: "Unauthorized" }) unless user

  body = parse_json_body(req)
  next json(res, 400, { error: "Invalid JSON body" }) if body.nil?

  served_id = body["served_question_id"].to_s
  student_answer = body["student_answer"].to_s
  timed_out = !!body["timed_out"]
  mode = body["mode"].to_s
  duration_seconds = body["duration_seconds"].to_i
  mode = "practice" unless %w[practice exam].include?(mode)
  next json(res, 422, { error: "served_question_id is required" }) if served_id.empty?

  question = lookup_served_question(user[:id], served_id)
  next json(res, 404, { error: "Question not found" }) unless question

  correct = timed_out ? false : compare_answers(question["answer"], student_answer)
  store_attempt!(user[:id], served_id, question, student_answer, correct, timed_out, mode, duration_seconds)

  json(
    res,
    200,
    {
      correct: correct,
      correct_answer: question["answer"],
      steps: question["steps"],
      explanation: question["explanation"],
      progress: progress_payload(user[:id]),
      learning_note: begin
        p = progress_payload(user[:id])
        weak = p[:weak_topics] || []
        weak.empty? ? "Learning update: building baseline across topics." : "Learning update: extra focus next on #{weak.join(', ')}."
      end
    }
  )
end

# Serve static files for frontend.
server.mount("/", WEBrick::HTTPServlet::FileHandler, ROOT, FancyIndexing: false)

puts "Math Buddy server running on http://#{HOST}:#{PORT}"
server.start
