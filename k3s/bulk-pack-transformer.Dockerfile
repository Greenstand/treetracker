# Local-only build of bulk-pack-transformer. Its own Dockerfile has no native
# toolchain, so `npm ci` cannot build bcrypt on arm64/musl and the image fails
# to build on Apple Silicon.
FROM node:16-alpine
WORKDIR /app
ENV PATH /app/node_modules/.bin:$PATH
COPY package.json ./
COPY package-lock.json ./
RUN apk add --no-cache --virtual .build-deps python3 make g++ \
 && npm ci --silent \
 && apk del .build-deps
COPY . ./
CMD [ "node", "." ]
