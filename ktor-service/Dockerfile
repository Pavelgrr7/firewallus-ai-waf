FROM eclipse-temurin:21-jdk-alpine AS build
WORKDIR /home/gradle/src

# Gradle Wrapper
COPY gradlew .
COPY gradle/ gradle/
RUN sed -i 's/\r$//' gradlew && chmod +x gradlew
# Gradle-9.3.0 в отдельном слое
RUN --mount=type=cache,id=ktor-gradle,target=/root/.gradle \
    ./gradlew --version --no-daemon

# только файлы конфигурации зависимостей
COPY build.gradle.kts settings.gradle.kts gradle.properties* ./

COPY src/ src/

# BuildKit
# Флаг --mount сохранит скачанные библиотеки (Ktor, Kotlin и т.д.) между запусками
RUN --mount=type=cache,id=ktor-gradle,target=/root/.gradle \
    ./gradlew buildFatJar --no-daemon -x test

FROM eclipse-temurin:21-jre-alpine AS run
WORKDIR /app

RUN addgroup -S ktor && adduser -S ktor -G ktor

COPY --from=build --chown=ktor:ktor /home/gradle/src/build/libs/*-all.jar /app/app.jar

USER ktor:ktor

EXPOSE 3000

ENTRYPOINT ["java", "-Xmx256m", "-XX:+UseSerialGC", "-jar", "/app/app.jar"]