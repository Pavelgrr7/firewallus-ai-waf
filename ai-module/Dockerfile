FROM python:3.12-slim

WORKDIR /app

RUN groupadd -r aimodule && useradd -r -g aimodule aimodule

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY --chown=aimodule:aimodule . .

USER aimodule

EXPOSE 8001

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8001"]
