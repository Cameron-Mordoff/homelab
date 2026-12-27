FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY bot.py problems.py main.py ./
# nobody:users, same as the rest of the Unraid containers
USER 99:100
CMD ["python", "-u", "main.py"]
