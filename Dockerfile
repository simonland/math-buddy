FROM ruby:3.3-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
  build-essential \
  libsqlite3-dev \
  && rm -rf /var/lib/apt/lists/*

RUN gem install sqlite3 webrick --no-document

WORKDIR /app
COPY . /app

ENV HOST=0.0.0.0
ENV PORT=4567

EXPOSE 4567

CMD ["ruby", "server.rb"]
