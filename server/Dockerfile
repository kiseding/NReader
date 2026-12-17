FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && mkdir /data && chown 10001 /data
COPY app.py books.py library.py discovery.py albums.py web.py ./
ENV DATA_DIR=/data PYTHONDONTWRITEBYTECODE=1
USER 10001:10001
CMD ["uvicorn", "app:create_app", "--factory", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
