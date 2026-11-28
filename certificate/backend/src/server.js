// Run the Certificate Service locally without Lambda:  npm start   (= node --env-file=.env src/server.js, from certificate\backend)
import app from './app.js';

const port = Number(process.env.PORT || 3003);
app.listen(port, () => console.log(`Certificate Service on http://localhost:${port}`));
